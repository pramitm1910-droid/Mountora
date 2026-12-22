import CryptoKit
import Foundation

/// Native admission for one fixed Finder tree. Names and handles are checked
/// independently of the HTTP layer against snapshots returned by USBWriteSession.
final class OrdinaryFinderBoundary {
    struct Fixture: Decodable {
        let path: String
        let bytes: UInt64
        let sha256: String
    }

    static let tree = "MacdroidBridge-Personal-Test"
    static let nested = tree + "/Nested"
    static let original = tree + "/Small mixed.bin"
    static let renamed = tree + "/Small mixed renamed.bin"
    private let fixtures: [String: Fixture]
    private let root: UInt32
    private var live: [UInt32: String] = [:]
    private var uploaded: Set<String> = []
    private var created: Set<String> = []
    private var retired: Set<UInt32> = []
    private var readCoverage: [String: IndexSet] = [:]
    private var readBytes: [String: UInt64] = [:]
    private(set) var cleaned = false
    private var emptyAtStart = false
    private var didRename = false
    private var outstanding: (String, String?, UInt32?)?

    init(_ manifest: Data, root: UInt32) throws {
        let fixture = try JSONDecoder().decode([Fixture].self, from: manifest)
        var files: [String: Fixture] = [:]
        for item in fixture {
            let path = Self.tree + "/" + item.path
            guard files[path] == nil, (1...NativeWrites.maximumSize).contains(item.bytes),
                  item.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
                throw GuardedHostFailure.scope
            }
            files[path] = item
        }
        guard Set(files.keys) == [Self.original, Self.nested + "/Unicode café.bin",
                                  Self.nested + "/Sustained mixed.bin"] else { throw GuardedHostFailure.scope }
        self.fixtures = files
        self.root = root
    }

    func begin(_ method: String, parent: UInt32?, handle: UInt32?, destination: UInt32?,
               name: String?, size: UInt64?, offset: UInt64?, count: Int?, replacing: UInt32?) throws {
        guard outstanding == nil, !cleaned, replacing == nil else { throw GuardedHostFailure.scope }
        let from = handle.flatMap { live[$0] }
        let directory = parent == root ? "" : parent.flatMap { live[$0] }
        let target = directory.flatMap { folder in
            name.map { (folder.isEmpty ? "" : folder + "/") + $0.precomposedStringWithCanonicalMapping }
        }
        switch method {
        case "hello":
            guard !emptyAtStart else { throw GuardedHostFailure.scope }
        case "read":
            guard let from, let fixture = fixture(at: from), let offset, let count,
                  (1...OrdinaryReadWindow.size).contains(count), offset <= fixture.bytes else {
                throw GuardedHostFailure.scope
            }
            if offset == fixture.bytes {
                // The WebDAV streamer uses one zero-byte EOF probe after GET.
                guard count == 1 else { throw GuardedHostFailure.scope }
            } else {
                guard UInt64(count) <= fixture.bytes - offset,
                      readBytes[fixture.path, default: 0] + UInt64(count) <= fixture.bytes * 3 else {
                    throw GuardedHostFailure.scope
                }
                readBytes[fixture.path, default: 0] += UInt64(count)
                readCoverage[fixture.path, default: IndexSet()].insert(integersIn: Int(offset)..<(Int(offset) + count))
            }
        case "mkdir":
            guard emptyAtStart, let target, [Self.tree, Self.nested].contains(target),
                  !created.contains(target), !live.values.contains(target) else { throw GuardedHostFailure.scope }
        case "put":
            guard emptyAtStart, let target, let fixture = fixtures[target], fixture.bytes == size,
                  !uploaded.contains(target), !live.values.contains(target) else { throw GuardedHostFailure.scope }
        case "move":
            guard from == Self.original, target == Self.renamed, parent == destination,
                  !didRename, !live.values.contains(Self.renamed) else { throw GuardedHostFailure.scope }
        case "delete":
            guard let from, let handle, let directory,
                  String(from.prefix(upTo: from.lastIndex(of: "/") ?? from.startIndex)) == directory,
                  uploaded.count == fixtures.count, didRename,
                  fixtures.values.allSatisfy({ readCoverage[$0.path]?.count == Int($0.bytes) }) else {
                throw GuardedHostFailure.scope
            }
            if [Self.tree, Self.nested].contains(from) {
                guard !live.values.contains(where: { $0.hasPrefix(from + "/") }) else {
                    throw GuardedHostFailure.scope
                }
            }
            retired.insert(handle)
        default:
            throw GuardedHostFailure.scope
        }
        outstanding = (method, target ?? from, handle)
    }

    var isCleaning: Bool { cleaned || outstanding?.0 == "delete" }
    var canClose: Bool { cleaned && outstanding == nil }

    func uploadFixture() throws -> Fixture {
        guard let request = outstanding, request.0 == "put", let target = request.1,
              let fixture = fixtures[target] else { throw GuardedHostFailure.scope }
        return fixture
    }

    func finish(status: Int, objects: [[String: Any]]?) throws {
        guard let request = outstanding, status == 200 else { throw GuardedHostFailure.scope }
        outstanding = nil
        if request.0 == "read" { return }
        guard let objects else { throw GuardedHostFailure.scope }
        var expected = Set(live.values)
        switch request.0 {
        case "hello":
            guard objects.isEmpty else { throw GuardedHostFailure.scope }
            emptyAtStart = true
        case "mkdir", "put":
            guard let target = request.1 else { throw GuardedHostFailure.scope }
            expected.insert(target)
            if request.0 == "mkdir" { created.insert(target) }
            else { uploaded.insert(target) }
        case "move":
            expected.remove(Self.original)
            expected.insert(Self.renamed)
            didRename = true
        case "delete":
            guard let target = request.1 else { throw GuardedHostFailure.scope }
            expected.remove(target)
        default:
            throw GuardedHostFailure.scope
        }
        let folders: Set<String> = [Self.tree, Self.nested]
        var next: [UInt32: String] = [:]
        for row in objects where row["format"] as? UInt16 == 0x3001 && row["parent"] as? UInt32 == root {
            try add(row, to: &next, folders: folders, expected: expected)
        }
        for row in objects where row["format"] as? UInt16 == 0x3001 && row["parent"] as? UInt32 != root {
            try add(row, to: &next, folders: folders, expected: expected)
        }
        for row in objects where row["format"] as? UInt16 != 0x3001 {
            try add(row, to: &next, folders: folders, expected: expected)
        }
        guard Set(next.values) == expected, next.count == expected.count else { throw GuardedHostFailure.scope }
        let removed = Set(live.keys).subtracting(next.keys)
        let added = Set(next.keys).subtracting(live.keys)
        switch request.0 {
        case "mkdir", "put":
            guard removed.isEmpty, added.count == 1 else { throw GuardedHostFailure.scope }
        case "delete":
            guard added.isEmpty, removed == Set([request.2].compactMap { $0 }) else {
                throw GuardedHostFailure.scope
            }
        default:
            guard removed.isEmpty, added.isEmpty else { throw GuardedHostFailure.scope }
        }
        for (handle, path) in live where next[handle] != nil {
            let shouldBe = request.0 == "move" && handle == request.2 ? Self.renamed : path
            guard next[handle] == shouldBe else { throw GuardedHostFailure.scope }
        }
        live = next
        if request.0 == "delete" && live.isEmpty { cleaned = true }
    }

    private func add(_ row: [String: Any], to next: inout [UInt32: String],
                     folders: Set<String>, expected: Set<String>) throws {
        guard let handle = row["handle"] as? UInt32, handle != root, !retired.contains(handle),
              next[handle] == nil, let parent = row["parent"] as? UInt32, let name = row["name"] as? String,
              !name.contains("/"), let format = row["format"] as? UInt16 else { throw GuardedHostFailure.scope }
        let base = parent == root ? "" : next[parent]
        guard let base else { throw GuardedHostFailure.scope }
        let path = (base.isEmpty ? "" : base + "/") + name.precomposedStringWithCanonicalMapping
        guard expected.contains(path), folders.contains(path) == (format == 0x3001) else {
            throw GuardedHostFailure.scope
        }
        if let fixture = fixture(at: path) {
            guard row["size"] as? UInt64 == fixture.bytes, row["readable"] as? Bool == true else {
                throw GuardedHostFailure.scope
            }
        }
        next[handle] = path
    }

    private func fixture(at path: String) -> Fixture? {
        fixtures[path == Self.renamed ? Self.original : path]
    }
}
