import Foundation

/// Resolves the SSM target string for an ECS Exec tunnel at start time:
/// `ecs:<cluster>_<task-id>_<runtime-id>`. Task IDs churn on every
/// deploy, so this always queries for the current running task.
enum ECSTargetResolver {

    enum ResolveError: LocalizedError {
        case noRunningTasks(cluster: String)
        case execDisabled
        case noConnectedAgent
        case exhausted(Int)
        case cliFailure(String)

        var errorDescription: String? {
            switch self {
            case .noRunningTasks(let cluster): "No running tasks in \(cluster)"
            case .execDisabled: "ECS Exec not enabled on the task — ask devops to set --enable-execute-command"
            case .noConnectedAgent: "No container with a running ECS Exec agent — task may still be starting"
            case .exhausted(let n): "All \(n) exec-capable containers refused the session — agents may be stale, try redeploying the service"
            case .cliFailure(let message): message
            }
        }
    }

    struct Resolved {
        let target: String
        let taskId: String
        let containerName: String
    }

    /// `awsArgs` carries --profile/--region, or nothing when MFA
    /// credentials are injected via environment.
    static func resolve(
        cluster: String,
        service: String?,
        awsPath: String,
        awsArgs: [String],
        environment: [String: String],
        excluding: Set<String> = []
    ) async throws -> Resolved {
        guard !cluster.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ResolveError.cliFailure("Tunnel has no ECS cluster set — edit it in Settings")
        }

        var listArgs = ["ecs", "list-tasks", "--cluster", cluster,
                        "--desired-status", "RUNNING", "--output", "json"]
        if let service { listArgs += ["--service-name", service] }
        listArgs += awsArgs

        let listOut = try await run(awsPath, listArgs, environment)
        struct TaskList: Decodable { let taskArns: [String] }
        let arns = (try? JSONDecoder().decode(TaskList.self, from: Data(listOut.utf8)))?.taskArns ?? []
        guard !arns.isEmpty else {
            throw ResolveError.noRunningTasks(cluster: cluster)
        }

        // One describe call for up to 10 tasks; scan for the first container
        // whose ExecuteCommandAgent is actually RUNNING. containers.first is
        // a trap: log-router sidecars often have a dead agent, and SSM then
        // fails with TargetNotConnected despite a healthy task.
        let describeArgs = ["ecs", "describe-tasks", "--cluster", cluster,
                            "--tasks"] + Array(arns.prefix(10)) + ["--output", "json"] + awsArgs
        let describeOut = try await run(awsPath, describeArgs, environment)

        struct Describe: Decodable {
            struct Task: Decodable {
                struct Container: Decodable {
                    struct ManagedAgent: Decodable {
                        let name: String?
                        let lastStatus: String?
                    }
                    let name: String?
                    let runtimeId: String?
                    let managedAgents: [ManagedAgent]?
                }
                let taskArn: String?
                let enableExecuteCommand: Bool?
                let containers: [Container]
            }
            let tasks: [Task]
        }

        guard let parsed = try? JSONDecoder().decode(Describe.self, from: Data(describeOut.utf8)),
              !parsed.tasks.isEmpty else {
            throw ResolveError.cliFailure("Couldn't read task details for \(cluster)")
        }

        var sawExecEnabled = false
        var candidateCount = 0
        for task in parsed.tasks {
            guard task.enableExecuteCommand == true, let taskArn = task.taskArn else { continue }
            sawExecEnabled = true
            for container in task.containers {
                guard let runtimeId = container.runtimeId,
                      container.managedAgents?.contains(where: {
                          $0.name == "ExecuteCommandAgent" && $0.lastStatus == "RUNNING"
                      }) == true else { continue }
                candidateCount += 1
                let taskId = taskArn.components(separatedBy: "/").last ?? taskArn
                let target = "ecs:\(cluster)_\(taskId)_\(runtimeId)"
                // Skip targets that already refused a session this run —
                // a stale agent reports RUNNING but rejects StartSession.
                guard !excluding.contains(target) else { continue }
                return Resolved(
                    target: target,
                    taskId: taskId,
                    containerName: container.name ?? "unknown"
                )
            }
        }
        if candidateCount > 0 { throw ResolveError.exhausted(candidateCount) }
        throw sawExecEnabled ? ResolveError.noConnectedAgent : ResolveError.execDisabled
    }

    private static func run(_ path: String, _ args: [String], _ env: [String: String]) async throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // Drain both pipes WHILE the process runs. Reading only after
                // exit deadlocks once output exceeds the ~64KB pipe buffer —
                // describe-tasks for 10 tasks does exactly that.
                var outData = Data()
                var errData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global().async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }

                var timedOut = false
                DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
                    if proc.isRunning {
                        timedOut = true
                        proc.terminate()
                    }
                }

                proc.waitUntilExit()
                group.wait()

                if timedOut {
                    continuation.resume(throwing: ResolveError.cliFailure("AWS call timed out after 30s"))
                    return
                }
                let out = String(data: outData, encoding: .utf8) ?? ""
                let err = String(data: errData, encoding: .utf8) ?? ""
                if proc.terminationStatus == 0 {
                    continuation.resume(returning: out)
                } else {
                    continuation.resume(throwing: ResolveError.cliFailure(String(err.prefix(300))))
                }
            }
        }
    }
}
