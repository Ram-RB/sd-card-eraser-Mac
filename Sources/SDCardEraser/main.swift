import SwiftUI
import Foundation
import IOKit
import IOKit.storage

enum CardState: Equatable {
    case ready, erasing, success, failed(String)
}

struct SDCard: Identifiable, Equatable {
    let id: String
    let hardwarePath: String
    var hubNumber: Int = 0
    var cardNumber: Int = 0
    var name: String
    let size: Int64
    let connection: String
    var selected = false
    var state: CardState = .ready

    var sizeText: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
    var portLabel: String { "\(hubNumber).\(cardNumber)" }
    var slotIndex: Int { hubNumber > 0 && cardNumber > 0 ? ((hubNumber - 1) * 16 + cardNumber) : 0 }
}

enum FormatChoice: String, CaseIterable, Identifiable {
    case exfat = "ExFAT"
    case fat32 = "FAT32"
    var id: String { rawValue }
    var diskutilName: String { self == .exfat ? "ExFAT" : "MS-DOS FAT32" }
}

@MainActor
final class CardStore: ObservableObject {
    @Published var cards: [SDCard] = []
    @Published var scanning = false
    @Published var activeJobs = 0
    @Published var eventLog: [String] = []
    @Published var scanError: String?
    @Published var automaticMode = false
    @Published var calibrationMode = false
    @Published var calibrationMessage = ""
    @Published var calibrationLocked = false
    private let worker = DiskWorker()
    private var completedSlots: Set<Int> = []
    private var failedSlots: Set<Int> = []
    private var runningSlots: Set<Int> = []
    private var sessionSlotMap: [String: Int] = [:]
    private var slotHardwarePaths: [Int: String] = [:]
    private var previousPresentKeys: Set<String> = []
    private var vacantSlots: Set<Int> = []
    private var automaticFormat: FormatChoice = .exfat
    private var automaticName = "SDCARD"

    var selectedCount: Int { cards.filter(\.selected).count }
    var isBusy: Bool { activeJobs > 0 }

    func refresh() async {
        guard !scanning else { return }
        scanning = true
        let old = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        do {
            var found = try await worker.scan()
            assignPortNumbers(to: &found)
            let presentSlots = Set(found.map(\.slotIndex).filter { $0 > 0 })
            completedSlots.formIntersection(presentSlots)
            failedSlots.formIntersection(presentSlots)
            for i in found.indices {
                found[i].selected = old[found[i].id]?.selected ?? false
                if let previous = old[found[i].id], previous.name == found[i].name {
                    found[i].state = previous.state
                }
                let slot = found[i].slotIndex
                if runningSlots.contains(slot) { found[i].state = .erasing }
                else if completedSlots.contains(slot) { found[i].state = .success }
                else if failedSlots.contains(slot) {
                    let message = old[found[i].id].flatMap {
                        if case .failed(let text) = $0.state { return text }; return nil
                    } ?? "Formatting failed"
                    found[i].state = .failed(message)
                }
            }
            cards = found
            scanError = nil
            log("Detected \(found.count) external physical disk(s).")
        } catch {
            scanError = error.localizedDescription
            log("Scan failed: \(error.localizedDescription)")
        }
        scanning = false
    }

    func startAutomatic(format: FormatChoice, volumeName: String) {
        guard calibrationLocked, !sessionSlotMap.isEmpty else {
            calibrationMessage = "Finish calibration before starting Automatic Mode."
            log("Automatic mode blocked: calibration is not finished.")
            return
        }
        automaticFormat = format
        automaticName = exactName(volumeName)
        automaticMode = true
        log("Automatic mode armed. Newly detected mapped cards will be erased.")
    }

    func startCalibration() {
        guard !calibrationLocked else {
            calibrationMessage = "Calibration is locked. Reset Calibration to make changes."
            log("Calibration change blocked because the saved mapping is locked.")
            return
        }
        stopAutomatic()
        calibrationMode = true
        calibrationMessage = "Insert the card in physical port 1.1, wait for detection, then click Lock This Card."
    }

    func finishCalibration() {
        guard !sessionSlotMap.isEmpty else {
            calibrationMessage = "Lock at least one card before finishing calibration."
            return
        }
        calibrationMode = false
        calibrationLocked = true
        calibrationMessage = "Calibration locked for this app session."
        log("Port calibration locked for this session with \(sessionSlotMap.count) slots.")
    }

    func resetCalibration() {
        sessionSlotMap.removeAll()
        slotHardwarePaths.removeAll()
        previousPresentKeys.removeAll()
        vacantSlots.removeAll()
        completedSlots.removeAll()
        failedSlots.removeAll()
        calibrationLocked = false
        calibrationMode = true
        for index in cards.indices { cards[index].hubNumber = 0; cards[index].cardNumber = 0 }
        calibrationMessage = "Mapping cleared. Insert one card and assign it to a slot."
        log("All calibrated port mappings were cleared.")
    }

    func lockNextDetectedCard() {
        guard calibrationMode else { return }
        let unmapped = cards.indices.filter { cards[$0].hubNumber == 0 || cards[$0].cardNumber == 0 }
        guard unmapped.count == 1, let index = unmapped.first else {
            calibrationMessage = unmapped.isEmpty
                ? "No unassigned card detected. Insert one card and click Refresh."
                : "\(unmapped.count) unassigned cards detected. Leave only one unassigned card inserted."
            return
        }
        let key = sessionIdentity(for: cards[index])
        if sessionSlotMap[key] != nil {
            calibrationMessage = "This reader is already locked. Insert the next physical reader card."
            return
        }
        guard let slot = (1...64).first(where: { !Set(sessionSlotMap.values).contains($0) }) else {
            calibrationMessage = "All 64 ports are already calibrated."
            return
        }
        sessionSlotMap[key] = slot
        slotHardwarePaths[slot] = cards[index].hardwarePath
        cards[index].hubNumber = ((slot - 1) / 16) + 1
        cards[index].cardNumber = ((slot - 1) % 16) + 1
        let next = slot + 1
        calibrationMessage = next <= 64
            ? "Locked \(cards[index].portLabel). Insert the card in physical port \(slotLabel(next)), then click Lock This Card."
            : "All 64 ports locked. Click Finish Calibration."
        log("Locked \(cards[index].id) to port \(cards[index].portLabel).")
    }

    private func slotLabel(_ slot: Int) -> String {
        "\(((slot - 1) / 16) + 1).\(((slot - 1) % 16) + 1)"
    }

    func stopAutomatic() {
        automaticMode = false
        log("Automatic mode stopped.")
    }

    func automaticTick() async {
        guard automaticMode else { return }
        await refresh()
        guard automaticMode else { return }
        let pending = cards.filter {
            $0.hubNumber > 0 && $0.cardNumber > 0
                && !completedSlots.contains($0.slotIndex)
                && !failedSlots.contains($0.slotIndex)
                && !runningSlots.contains($0.slotIndex)
                && $0.state == .ready
        }
        guard !pending.isEmpty else { return }
        for card in pending { launchAutomaticErase(card) }
    }

    private func launchAutomaticErase(_ card: SDCard) {
        let slot = card.slotIndex
        guard slot > 0, !runningSlots.contains(slot) else { return }
        runningSlots.insert(slot)
        activeJobs += 1
        if let index = cards.firstIndex(where: { $0.id == card.id }) { cards[index].state = .erasing }
        let formatName = automaticFormat.diskutilName
        let volumeLabel = exactName(automaticName)
        log("Port \(card.portLabel) started formatting.")
        Task { [worker] in
            let result: Result<Void, Error>
            do {
                try await worker.erase(disk: card.id, format: formatName, label: volumeLabel)
                result = .success(())
            } catch { result = .failure(error) }

            runningSlots.remove(slot)
            activeJobs = max(0, activeJobs - 1)
            switch result {
            case .success:
                completedSlots.insert(slot)
                failedSlots.remove(slot)
                if let index = cards.firstIndex(where: { $0.slotIndex == slot }) {
                    cards[index].state = .success
                    cards[index].name = volumeLabel
                }
                log("Port \(card.portLabel) (\(card.id)) completed.")
            case .failure(let error):
                failedSlots.insert(slot)
                completedSlots.remove(slot)
                if let index = cards.firstIndex(where: { $0.slotIndex == slot }) {
                    cards[index].state = .failed(error.localizedDescription)
                }
                log("Port \(card.portLabel) (\(card.id)) failed: \(error.localizedDescription)")
            }
        }
    }

    func eraseSelected(format: FormatChoice, volumeName: String) async {
        let selected = cards.filter(\.selected).sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
        let targets = selected.map { (disk: $0.id, port: $0.portLabel, name: exactName(volumeName)) }
        guard !targets.isEmpty else { return }
        activeJobs = targets.count
        await withTaskGroup(of: (String, Result<Void, Error>).self) { group in
            for target in targets {
                let id = target.disk
                if let idx = cards.firstIndex(where: { $0.id == id }) { cards[idx].state = .erasing }
                group.addTask { [worker] in
                    do { try await worker.erase(disk: id, format: format.diskutilName, label: target.name); return (id, .success(())) }
                    catch { return (id, .failure(error)) }
                }
            }
            for await (id, result) in group {
                activeJobs -= 1
                guard let idx = cards.firstIndex(where: { $0.id == id }) else { continue }
                switch result {
                case .success:
                    cards[idx].state = .success; cards[idx].selected = false
                    let assigned = targets.first(where: { $0.disk == id })?.name ?? "SDCARD"
                    cards[idx].name = assigned
                    completedSlots.insert(cards[idx].slotIndex)
                    failedSlots.remove(cards[idx].slotIndex)
                    let port = targets.first(where: { $0.disk == id })?.port ?? "?.?"
                    log("Port \(port) (\(id)) erased and renamed \(assigned).")
                case .failure(let error):
                    cards[idx].state = .failed(error.localizedDescription)
                    failedSlots.insert(cards[idx].slotIndex)
                    completedSlots.remove(cards[idx].slotIndex)
                    let port = targets.first(where: { $0.disk == id })?.port ?? "?.?"
                    log("Port \(port) (\(id)) failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func exactName(_ input: String) -> String {
        let clean = input.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == " " }
        return String((clean.isEmpty ? "SDCARD" : clean).prefix(11))
    }

    private func assignPortNumbers(to cards: inout [SDCard]) {
        cards.sort { $0.hardwarePath.localizedStandardCompare($1.hardwarePath) == .orderedAscending }
        let presentKeys = Set(cards.map { sessionIdentity(for: $0) })
        if calibrationLocked {
            let disappeared = previousPresentKeys.subtracting(presentKeys)
            for key in disappeared {
                guard let slot = sessionSlotMap[key] else { continue }
                if runningSlots.contains(slot) { continue }
                vacantSlots.insert(slot)
                completedSlots.remove(slot)
                failedSlots.remove(slot)
                log("Port \(slotLabel(slot)) is now empty.")
            }

            for card in cards {
                if let slot = sessionSlotMap[sessionIdentity(for: card)] {
                    vacantSlots.remove(slot)
                }
            }

            var newIndices = cards.indices.filter { sessionSlotMap[sessionIdentity(for: cards[$0])] == nil }
            let missingRunning = sessionSlotMap.filter { !presentKeys.contains($0.key) && runningSlots.contains($0.value) }
            if newIndices.count == 1, missingRunning.count == 1,
               let index = newIndices.first, let old = missingRunning.first,
               slotHardwarePaths[old.value] == cards[index].hardwarePath {
                sessionSlotMap.removeValue(forKey: old.key)
                sessionSlotMap[sessionIdentity(for: cards[index])] = old.value
                newIndices.removeAll()
            }

            if newIndices.count == 1, vacantSlots.count == 1,
               let index = newIndices.first, let slot = vacantSlots.first,
               slotHardwarePaths[slot] == cards[index].hardwarePath {
                sessionSlotMap[sessionIdentity(for: cards[index])] = slot
                vacantSlots.remove(slot)
                log("Replacement disk \(cards[index].id) reclaimed port \(slotLabel(slot)).")
            }
        }

        for index in cards.indices {
            let identity = sessionIdentity(for: cards[index])
            if let fixedSlot = sessionSlotMap[identity], (1...64).contains(fixedSlot) {
                cards[index].hubNumber = ((fixedSlot - 1) / 16) + 1
                cards[index].cardNumber = ((fixedSlot - 1) % 16) + 1
            } else {
                cards[index].hubNumber = 0
                cards[index].cardNumber = 0
            }
        }
        cards.sort {
            ($0.hubNumber, $0.cardNumber) < ($1.hubNumber, $1.cardNumber)
        }
        previousPresentKeys = presentKeys
    }

    func assignAmbiguousReplacement(to slot: Int) {
        guard automaticMode, vacantSlots.contains(slot) else { return }
        let unmapped = cards.indices.filter { cards[$0].slotIndex == 0 }
        guard unmapped.count == 1, let index = unmapped.first else {
            log("Cannot assign replacement: \(unmapped.count) unassigned cards are present.")
            return
        }
        guard slotHardwarePaths[slot] == cards[index].hardwarePath else {
            log("Replacement reader does not match port \(slotLabel(slot)).")
            return
        }
        sessionSlotMap[sessionIdentity(for: cards[index])] = slot
        vacantSlots.remove(slot)
        completedSlots.remove(slot)
        cards[index].hubNumber = ((slot - 1) / 16) + 1
        cards[index].cardNumber = ((slot - 1) % 16) + 1
        cards[index].state = .ready
        log("Replacement manually assigned to port \(slotLabel(slot)).")
    }

    private func sessionIdentity(for card: SDCard) -> String {
        card.hardwarePath
    }

    private func log(_ text: String) {
        let stamp = Date.now.formatted(date: .omitted, time: .standard)
        eventLog.insert("\(stamp)  \(text)", at: 0)
        eventLog = Array(eventLog.prefix(100))
    }
}

struct DiskWorker: Sendable {
    enum DiskError: LocalizedError {
        case command(String), unsafe(String)
        var errorDescription: String? {
            switch self { case .command(let s): return s; case .unsafe(let s): return "Safety check rejected \(s)" }
        }
    }

    func scan() async throws -> [SDCard] {
        let data = try run(["list", "-plist"], timeout: 20)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let names = plist?["WholeDisks"] as? [String] ?? []
        let diskEntries = plist?["AllDisksAndPartitions"] as? [[String: Any]] ?? []
        var result: [SDCard] = []
        for name in names {
            guard let info = try? info(name), isSafe(info) else { continue }
            let entry = diskEntries.first { ($0["DeviceIdentifier"] as? String) == name }
            let volume = entry.flatMap { preferredVolumeName(in: $0) }
            let media = volume ?? info["VolumeName"] as? String ?? info["MediaName"] as? String ?? "Untitled SD Card"
            let size = (info["TotalSize"] as? NSNumber)?.int64Value ?? 0
            let bus = info["BusProtocol"] as? String ?? "External"
            let treePath = info["IORegistryEntryPath"] as? String
                ?? info["DeviceTreePath"] as? String
                ?? "unmapped"
            let location = info["DeviceLocation"] as? String ?? ""
            let registryName = info["IORegistryEntryName"] as? String ?? ""
            let serial = info["USBSerialNumber"] as? String
                ?? info["SerialNumber"] as? String
                ?? info["DeviceSerialNumber"] as? String
                ?? ""
            let usbLocation = usbLocationID(for: name) ?? "unknown-usb-location"
            let path = [treePath, location, registryName, serial, usbLocation].joined(separator: "|")
            result.append(SDCard(id: name, hardwarePath: path, name: media, size: size, connection: bus))
        }
        return result.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    private func usbLocationID(for disk: String) -> String? {
        let matching = disk.withCString { pointer in
            IOBSDNameMatching(kIOMainPortDefault, 0, pointer)
        }
        guard let matching else { return nil }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard entry != 0 else { return nil }

        while entry != 0 {
            if let property = IORegistryEntryCreateCFProperty(
                entry,
                "locationID" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? NSNumber {
                IOObjectRelease(entry)
                return String(format: "usb-location:%08X", property.uint32Value)
            }

            var parent: io_registry_entry_t = 0
            let status = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            guard status == KERN_SUCCESS else { return nil }
            entry = parent
        }
        return nil
    }

    private func preferredVolumeName(in value: Any) -> String? {
        var names: [String] = []
        collectVolumeNames(in: value, into: &names)
        let systemNames = Set(["EFI", "PREBOOT", "RECOVERY", "VM", "UPDATE"])
        return names.first { !systemNames.contains($0.uppercased()) } ?? names.first
    }

    private func collectVolumeNames(in value: Any, into names: inout [String]) {
        if let dictionary = value as? [String: Any] {
            if let name = dictionary["VolumeName"] as? String, !name.isEmpty { names.append(name) }
            for child in dictionary.values {
                collectVolumeNames(in: child, into: &names)
            }
        } else if let array = value as? [Any] {
            for child in array {
                collectVolumeNames(in: child, into: &names)
            }
        }
    }

    func erase(disk: String, format: String, label: String) async throws {
        let current = try info(disk)
        guard isSafe(current) else { throw DiskError.unsafe(disk) }
        _ = try run(["eraseDisk", format, sanitizedLabel(label), "GPT", "/dev/\(disk)"], timeout: 300)
    }

    private func info(_ disk: String) throws -> [String: Any] {
        let data = try run(["info", "-plist", "/dev/\(disk)"], timeout: 20)
        return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] ?? [:]
    }

    private func isSafe(_ info: [String: Any]) -> Bool {
        // `info` is requested for identifiers from WholeDisks. Some card-reader
        // drivers omit the Whole key, so absence is treated as whole here.
        let whole = info["Whole"] as? Bool ?? true
        let internalDisk = info["Internal"] as? Bool ?? true
        let virtual = info["VirtualOrPhysical"] as? String == "Virtual"
        // Reader drivers are inconsistent about RemovableMedia, Ejectable and
        // BusProtocol. Internal=false is macOS's reliable external-media boundary.
        return whole && !internalDisk && !virtual
    }

    private func sanitizedLabel(_ input: String) -> String {
        let clean = input.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == " " }
        return String(clean.prefix(11)).isEmpty ? "SDCARD" : String(clean.prefix(11))
    }

    private func run(_ arguments: [String], timeout: TimeInterval) throws -> Data {
        let process = Process()
        let out = Pipe(), err = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = arguments
        process.standardOutput = out; process.standardError = err
        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            throw DiskError.command("diskutil timed out after \(Int(timeout)) seconds")
        }
        let output = out.fileHandleForReading.readDataToEndOfFile()
        if process.terminationStatus != 0 {
            let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "diskutil failed"
            throw DiskError.command(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }
}

struct ContentView: View {
    @StateObject private var store = CardStore()
    @State private var format = FormatChoice.exfat
    @State private var volumeName = "SDCARD"
    @State private var confirmingAutomatic = false
    @State private var confirmingReset = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Text("SD Card Eraser").font(.title.bold())
                    Text("External SD media only • up to 64 cards").foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Format", selection: $format) { ForEach(FormatChoice.allCases) { Text($0.rawValue).tag($0) } }.frame(width: 170)
                TextField("New card name", text: $volumeName).textFieldStyle(.roundedBorder).frame(width: 150)
                Button("Refresh") { Task { await store.refresh() } }.disabled(store.scanning || store.isBusy)
                if store.calibrationMode {
                    Button("Lock This Card") { store.lockNextDetectedCard() }
                    Button("Finish Calibration") { store.finishCalibration() }
                    Button("Reset Mapping", role: .destructive) { confirmingReset = true }
                } else if store.automaticMode {
                    Button("Stop Automatic", role: .destructive) { store.stopAutomatic() }
                } else {
                    if store.calibrationLocked {
                        Label("Calibration Locked", systemImage: "lock.fill").foregroundStyle(.green)
                        Button("Reset Calibration…", role: .destructive) { confirmingReset = true }
                    } else {
                        Button("Calibrate Ports") { store.startCalibration() }
                    }
                    Button("Start Automatic…") { confirmingAutomatic = true }
                }
            }.padding()
            Divider()
            slotBoard
            Divider()
            HStack {
                Text("\(store.cards.count) of 64 detected")
                let unmappedCount = store.cards.filter { $0.hubNumber == 0 }.count
                if unmappedCount > 0 { Text("• \(unmappedCount) unassigned").foregroundStyle(.orange) }
                if store.isBusy { ProgressView().controlSize(.small); Text("\(store.activeJobs) remaining") }
                if let error = store.scanError { Text("Scan error: \(error)").foregroundStyle(.red).lineLimit(1) }
                Spacer()
                Text(store.calibrationMode ? store.calibrationMessage : (store.eventLog.first ?? "Insert cards, then start Automatic Mode."))
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }.padding()
        }
        .frame(minWidth: 1100, minHeight: 500)
        .task {
            await store.refresh()
            while !Task.isCancelled {
                if store.automaticMode { await store.automaticTick() }
                else if store.calibrationMode { await store.refresh() }
                let delay: UInt64 = (store.calibrationMode || store.automaticMode) ? 1_000_000_000 : 3_000_000_000
                try? await Task.sleep(nanoseconds: delay)
            }
        }
        .confirmationDialog("Start Automatic Formatting?", isPresented: $confirmingAutomatic, titleVisibility: .visible) {
            Button("Start Automatic Mode", role: .destructive) {
                store.startAutomatic(format: format, volumeName: volumeName)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every currently detected and newly inserted mapped external disk will be erased automatically. Disconnect all non-SD external drives first.")
        }
        .confirmationDialog("Reset All Port Calibration?", isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("Reset Calibration", role: .destructive) { store.resetCalibration() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All Hub.Card assignments for this app session will be deleted. Calibration will restart from 1.1.")
        }
    }

    private var slotBoard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("64 Fixed Slots").font(.headline)
                Spacer()
                Circle().fill(.orange).frame(width: 9, height: 9); Text("Detected / Formatting").font(.caption)
                Circle().fill(.green).frame(width: 9, height: 9); Text("Complete").font(.caption)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 16), spacing: 5) {
                ForEach(1...64, id: \.self) { slot in
                    let hub = ((slot - 1) / 16) + 1
                    let card = ((slot - 1) % 16) + 1
                    let item = store.cards.first { $0.hubNumber == hub && $0.cardNumber == card }
                    VStack(spacing: 3) {
                        Text("\(hub).\(card)").font(.headline.monospacedDigit())
                        Text(item?.name ?? "No card")
                            .font(.caption2).lineLimit(1).truncationMode(.middle)
                        Text(statusText(item?.state))
                            .font(.system(size: 9, weight: .medium)).lineLimit(1)
                    }
                        .frame(maxWidth: .infinity, minHeight: 62, maxHeight: .infinity)
                        .background(RoundedRectangle(cornerRadius: 4).fill(slotColor(item?.state)))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.35)))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if store.automaticMode && item == nil {
                                store.assignAmbiguousReplacement(to: slot)
                            }
                        }
                }
            }
        }.padding().frame(maxHeight: .infinity)
    }

    private func slotColor(_ state: CardState?) -> Color {
        guard let state else { return .clear }
        switch state {
        case .success: return .green.opacity(0.75)
        case .failed: return .red.opacity(0.7)
        case .ready, .erasing: return .orange.opacity(0.75)
        }
    }

    private func statusText(_ state: CardState?) -> String {
        guard let state else { return "Empty" }
        switch state {
        case .ready: return "Detected"
        case .erasing: return "Formatting"
        case .success: return "Complete"
        case .failed: return "Failed"
        }
    }
}

@main struct SDCardEraserApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}
