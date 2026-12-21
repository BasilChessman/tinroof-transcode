import Foundation
import Combine

public enum TaskStatus: Equatable, Sendable {
    case waiting
    case held
    case running(Double)
    case completed
    case cancelled
    case failed(String)

    public var label: String {
        switch self {
        case .waiting: return "Waiting"
        case .held: return "Held"
        case .running(let p): return String(format: "Running %.0f%%", p * 100)
        case .completed: return "Completed"
        case .cancelled: return "Stopped"
        case .failed(let m): return "Error: " + (m.split(separator: "\n").last.map(String.init) ?? m)
        }
    }

    public var isRunning: Bool { if case .running = self { return true }; return false }
}

public final class BatchTask: ObservableObject, Identifiable, @unchecked Sendable {
    public let id = UUID()
    @Published public var spec: JobSpec
    @Published public var status: TaskStatus = .waiting
    public var log: [String] = []
    fileprivate var process: FFmpegProcess?
    fileprivate var downloader: Downloader?

    public init(spec: JobSpec) { self.spec = spec }
    public var title: String { spec.title }
}

/// Queue of conversion tasks. With `simultaneousTasks` at 0 (automatic) it runs as many at once as the
/// Mac can take (see `JobScheduler`); otherwise up to that number.
@MainActor
public final class BatchQueue: ObservableObject {
    @Published public private(set) var tasks: [BatchTask] = []
    @Published public var isProcessing = false
    @Published public var autoStart = false
    /// 0 = automatic.
    @Published public var simultaneousTasks = 0 { didSet { if simultaneousTasks != oldValue { pump() } } }
    /// Script or app run when every task has finished (AppleScript `.scpt`/`.applescript`, shell script, or app).
    @Published public var completionScript: URL?

    public var onLog: ((String) -> Void)?
    public var onTaskFinished: ((BatchTask) -> Void)?

    /// A task has run since processing started, so finishing means something was done.
    private var ranTasks = false
    private var removeWhenStopped = Set<UUID>()

    public init() {}

    /// With `keepExisting`, the output is renamed rather than replacing a file on disk or another task's output.
    @discardableResult
    public func add(_ spec: JobSpec, keepExisting: Bool = false) -> BatchTask {
        let task = BatchTask(spec: keepExisting ? unique(spec) : spec)
        tasks.append(task)
        if autoStart { start() } else if isProcessing { pump() }
        return task
    }

    private func unique(_ spec: JobSpec, ignoring id: UUID? = nil) -> JobSpec {
        // Lowercased: Mac volumes normally ignore case in file names.
        let claimed = Set(tasks.filter { $0.id != id && $0.status != .completed }.flatMap(\.spec.outputFiles).map { $0.path.lowercased() })
        return spec.renamed { claimed.contains($0.path.lowercased()) || FileManager.default.fileExists(atPath: $0.path) }
    }

    public func remove(_ ids: Set<UUID>) {
        for t in tasks where ids.contains(t.id) && t.status.isRunning { removeWhenStopped.insert(t.id); cancel(t) }
        tasks.removeAll { ids.contains($0.id) && !$0.status.isRunning }
    }

    /// Removes completed, stopped and failed tasks; waiting and held ones stay.
    public func clearFinished() {
        tasks.removeAll { $0.status == .completed || $0.status == .cancelled || $0.status.isFailure }
    }

    public func clear() { remove(Set(tasks.map(\.id))) }

    public func move(_ id: UUID, by offset: Int) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        let j = i + offset
        guard tasks.indices.contains(j) else { return }
        tasks.swapAt(i, j)
    }

    public func toggleHold(_ ids: Set<UUID>) {
        for t in tasks where ids.contains(t.id) {
            if t.status == .waiting { t.status = .held } else if t.status == .held { t.status = .waiting }
        }
        objectWillChange.send()
        if isProcessing { pump() }
    }

    public func repeatTasks(_ ids: Set<UUID>) {
        for t in tasks where ids.contains(t.id) && !t.status.isRunning { t.status = .waiting }
        objectWillChange.send()
        if isProcessing { pump() }
    }

    public func redirect(_ ids: Set<UUID>, to folder: URL) {
        for t in tasks where ids.contains(t.id) && !t.status.isRunning {
            t.spec = unique(t.spec.redirected(to: folder), ignoring: t.id)
        }
        objectWillChange.send()
    }

    /// Starts processing waiting tasks.
    public func start() {
        isProcessing = true
        pump()
    }

    /// Stops starting new tasks; running tasks finish.
    public func stopAfterCurrent() { isProcessing = false }

    public func cancelAll() {
        isProcessing = false
        for t in tasks where t.status.isRunning { cancel(t) }
    }

    /// Stops running tasks and drops waiting ones, so none of them starts later.
    public func stopEverything() {
        for t in tasks where t.status == .waiting { t.status = .cancelled }
        cancelAll()
        objectWillChange.send()
    }

    public func cancel(_ task: BatchTask) {
        task.process?.cancel()
        task.downloader?.cancel()
    }

    public var runningCount: Int { tasks.filter { $0.status.isRunning }.count }

    private func pump() {
        guard isProcessing else { return }
        while true {
            let running = tasks.filter { $0.status.isRunning }.map(\.spec)
            let waiting = tasks.filter { $0.status == .waiting }
            let next: BatchTask?
            if simultaneousTasks > 0 {
                next = running.count < simultaneousTasks ? waiting.first : nil
            } else {
                // Automatic: the first waiting task (in list order) that fits beside the running ones.
                next = waiting.first { JobScheduler.canStart($0.spec, alongside: running) }
            }
            guard let next else { break }
            run(next)
        }
        // A task that fails at once finishes inside run(), so a nested call may already have ended the batch.
        if isProcessing && runningCount == 0 && !tasks.contains(where: { $0.status == .waiting }) {
            isProcessing = false
            if ranTasks { ranTasks = false; runCompletionScript() }
        }
    }

    private func run(_ task: BatchTask) {
        ranTasks = true
        task.status = .running(0)
        task.log = []
        onLog?("Started: \(task.title)")
        if case .download(let url) = task.spec.kind, !PageResolver.isPlaylist(url) {
            let d = Downloader()
            task.downloader = d
            d.onProgress = { [weak task] p in DispatchQueue.main.async { if task?.status.isRunning == true { task?.status = .running(p) } } }
            Task {
                do {
                    _ = try await d.download(url, to: task.spec.output)
                    self.finish(task, .completed)
                } catch {
                    self.finish(task, (error as? URLError)?.code == .cancelled ? .cancelled : .failed(error.localizedDescription))
                }
            }
            return
        }
        guard let ffmpeg = FFmpegLocator.find() else { finish(task, .failed(MediaError.ffmpegMissing.localizedDescription)); return }
        let plan: FFmpegPlan
        do {
            plan = try CommandBuilder.plan(for: task.spec)
        } catch {
            finish(task, .failed(error.localizedDescription))
            return
        }
        let proc = FFmpegProcess(plan: plan, executable: ffmpeg)
        task.process = proc
        proc.onProgress = { [weak task] p in DispatchQueue.main.async { if task?.status.isRunning == true { task?.status = .running(p) } } }
        let isCheckStream: Bool = { if case .checkStream = task.spec.kind { return true }; return false }()
        proc.onLog = { [weak self, weak task] line in
            // Check Stream decodes to a null output; that output's own notes are not stream damage.
            if isCheckStream && line.hasPrefix("[null @") { return }
            DispatchQueue.main.async {
                task?.log.append(line)
                self?.onLog?(line)
            }
        }
        let isCheck: Bool = { if case .checkStream = task.spec.kind { return true }; return false }()
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = proc.run()
            DispatchQueue.main.async {
                switch outcome {
                case .completed:
                    if isCheck { self.onLog?(task.log.isEmpty ? "Check Stream: no errors found." : "Check Stream: \(task.log.count) problem(s) found.") }
                    self.finish(task, .completed)
                case .cancelled: self.finish(task, .cancelled)
                case .failed(let m): self.finish(task, .failed(m))
                }
            }
        }
    }

    private func finish(_ task: BatchTask, _ status: TaskStatus) {
        task.status = status
        task.process = nil
        task.downloader = nil
        onLog?("\(status.label): \(task.title)")
        onTaskFinished?(task)
        if removeWhenStopped.remove(task.id) != nil { tasks.removeAll { $0 === task } }
        objectWillChange.send()
        pump()
    }

    private func runCompletionScript() {
        guard let script = completionScript else { return }
        let p = Process()
        switch script.pathExtension.lowercased() {
        case "scpt", "applescript", "scptd":
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = [script.path]
        case "app":
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = [script.path]
        default:
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [script.path]
        }
        try? p.run()
        onLog?("Ran completion script \(script.lastPathComponent)")
    }
}
