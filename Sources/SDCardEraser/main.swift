import SwiftUI
import Foundation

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
    private let worker = DiskWorker()

    var selectedCount: Int { cards.filter(\.selected).count }
    var isBusy: Bool { activeJobs > 0 }

    func refresh() async {
        guard !isBusy else { return }
        scanning = true
        let old = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        do {
            var found = try await worker.scan()
            assignPortNumbers(to: &found)
            for i in found.indices { found[i].selected = old[found[i].id]?.selected ?? false }
            cards = found
            scanError = nil
            log("Detected \(found.count) external physical disk(s).")
        } catch {
            scanError = error.localizedDescription
            log("Scan failed: \(error.localizedDescription)")
        }
        scanning = false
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
                    let port = targets.first(where: { $0.disk == id })?.port ?? "?.?"
                    log("Port \(port) (\(id)) erased and renamed \(assigned).")
                case .failure(let error):
                    cards[idx].state = .failed(error.localizedDescription)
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
        let key = "SDCardHubMapV2"
        var mapping = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
        var used = Set(mapping.values)
        cards.sort { $0.hardwarePath.localizedStandardCompare($1.hardwarePath) == .orderedAscending }
        let paths = Array(Set(cards.map(\.hardwarePath)).sorted())
        for path in paths where mapping[path] == nil {
            let next = (1...4).first { !used.contains($0) } ?? ((used.max() ?? 0) + 1)
            mapping[path] = next
            used.insert(next)
        }
        for path in paths {
            let hub = mapping[path] ?? 0
            let indices = cards.indices.filter { cards[$0].hardwarePath == path }.sorted {
                cards[$0].id.localizedStandardCompare(cards[$1].id) == .orderedAscending
            }
            for (offset, index) in indices.enumerated() {
                cards[index].hubNumber = hub
                cards[index].cardNumber = offset + 1
            }
        }
        UserDefaults.standard.set(mapping, forKey: key)
        cards.sort {
            ($0.hubNumber, $0.cardNumber) < ($1.hubNumber, $1.cardNumber)
        }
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
        let data = try run(["list", "-plist"])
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
            let path = info["DeviceTreePath"] as? String
                ?? info["IORegistryEntryPath"] as? String
                ?? "unmapped:\(name)"
            result.append(SDCard(id: name, hardwarePath: path, name: media, size: size, connection: bus))
        }
        return result.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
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
        _ = try run(["eraseDisk", format, sanitizedLabel(label), "GPT", "/dev/\(disk)"])
    }

    private func info(_ disk: String) throws -> [String: Any] {
        let data = try run(["info", "-plist", "/dev/\(disk)"])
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

    private func run(_ arguments: [String]) throws -> Data {
        let process = Process()
        let out = Pipe(), err = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = arguments
        process.standardOutput = out; process.standardError = err
        try process.run(); process.waitUntilExit()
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
    @State private var confirming = false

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
            }.padding()
            Divider()
            if store.cards.isEmpty && !store.scanning {
                VStack(spacing: 12) {
                    Image(systemName: "sdcard").font(.system(size: 48)).foregroundStyle(.secondary)
                    Text("No SD Cards Detected").font(.title2.bold())
                    if let error = store.scanError {
                        Text("Scan error: \(error)").foregroundStyle(.red).multilineTextAlignment(.center).textSelection(.enabled)
                    } else {
                        Text("Insert cards into the USB hubs, then click Refresh.").foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table($store.cards) {
                    TableColumn("Erase") { $card in Toggle("", isOn: $card.selected).labelsHidden().disabled(store.isBusy) }.width(45)
                    TableColumn("Hub.Card") { $card in
                        Text(card.portLabel).font(.headline.monospacedDigit())
                    }.width(70)
                    TableColumn("Disk") { $card in Text(card.id).monospaced() }.width(70)
                    TableColumn("SD Card Name") { $card in
                        Label(card.name, systemImage: "sdcard").fontWeight(.medium)
                    }
                    TableColumn("Size") { $card in Text(card.sizeText) }.width(100)
                    TableColumn("Bus") { $card in Text(card.connection) }.width(80)
                    TableColumn("Status") { $card in statusView(card.state) }.width(170)
                }
            }
            Divider()
            HStack {
                Text("\(store.cards.count) detected • \(store.selectedCount) selected")
                if store.isBusy { ProgressView().controlSize(.small); Text("\(store.activeJobs) remaining") }
                Spacer()
                Button("Select All") { for i in store.cards.indices { store.cards[i].selected = true } }.disabled(store.isBusy || store.cards.isEmpty)
                Button("Erase Selected…", role: .destructive) { confirming = true }.disabled(store.isBusy || store.selectedCount == 0)
            }.padding()
            DisclosureGroup("Activity Log") {
                ScrollView { Text(store.eventLog.joined(separator: "\n")).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6) }.frame(height: 90)
            }.padding([.horizontal, .bottom])
        }
        .frame(minWidth: 850, minHeight: 560)
        .task { await store.refresh() }
        .confirmationDialog("Erase \(store.selectedCount) SD card(s)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Erase, Format and Rename", role: .destructive) {
                Task { await store.eraseSelected(format: format, volumeName: volumeName) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All data will be permanently removed. Every selected card will be named “\(volumeName)”. This cannot be undone.")
        }
    }

    @ViewBuilder private func statusView(_ state: CardState) -> some View {
        switch state {
        case .ready: Label("Ready", systemImage: "circle").foregroundStyle(.secondary)
        case .erasing: HStack { ProgressView().controlSize(.small); Text("Formatting…") }
        case .success: Label("Complete", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let message): Label("Failed", systemImage: "xmark.circle.fill").foregroundStyle(.red).help(message)
        }
    }
}

@main struct SDCardEraserApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}
