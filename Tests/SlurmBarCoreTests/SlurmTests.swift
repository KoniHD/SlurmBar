import Foundation
import XCTest
@testable import SlurmBarCore

final class SlurmTests: XCTestCase {
    private static let tag = "0123456789abcdef"

    /// Builds squeue's "<tag>%i|%P|%T|%S|%U|%R<tag>%j" record from fields in %i|%P|%j|%T|%R|%S|%U order.
    private func record(_ id: String, _ partition: String, _ name: String, _ state: String, _ reason: String,
                        _ start: String, _ uid: String, tag: String = tag) -> String {
        "\(tag)\(id)|\(partition)|\(state)|\(start)|\(uid)|\(reason)\(tag)\(name)"
    }

    /// Fixtures list queue records as readable "|"-separated fields; malformed ones are passed through.
    private func tagged(_ jobs: String) -> String {
        jobs.split(separator: "\n").map { line in
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            return f.count == 7 ? record(f[0], f[1], f[2], f[3], f[4], f[5], f[6]) : Self.tag + line
        }.joined(separator: "\n")
    }

    private func frame(nodes: String, jobs: String = "", rawJobs: String? = nil, jobStatus: Int = 0,
                       uid: String = "1000", tag: String = tag) -> String {
        "\(SlurmParser.nodeMarker)\n\(nodes)\n\(SlurmParser.jobMarker)\n\(SlurmParser.userPrefix)\(uid)\n\(SlurmParser.tagPrefix)\(tag)\n\(rawJobs ?? tagged(jobs))\n\(SlurmParser.jobStatusPrefix)\(jobStatus)\n\(SlurmParser.endMarker)\n"
    }

    func testNodeCategoriesAndSharedPartitionDoNotDoubleCount() throws {
        let snapshot = try SlurmParser.parse(frame(nodes: """
        cpu|n01|idle|0/64/0/64||up
        cpu|n02|mixed|32/32/0/64||up
        cpu|n03|allocated|64/0/0/64||up
        cpu|n04|draining|32/0/32/64||up
        cpu|n01|idle|0/64/0/64||up
        debug|n01|idle|0/64/0/64||up
        """))
        XCTAssertEqual(snapshot.partitions.map(\.name), ["cpu", "debug"])
        let cpu = snapshot.partitions[0]
        XCTAssertEqual(cpu.nodes.count, 4)
        XCTAssertEqual(cpu.idle, 1)
        XCTAssertEqual(cpu.mixed, 1)
        XCTAssertEqual(cpu.allocated, 1)
        XCTAssertEqual(cpu.unavailable, 1)
        XCTAssertEqual(snapshot.partitions[1].nodes.count, 1)
    }

    func testUnavailableFlagsOverrideIdleAndAllocation() {
        for state in ["idle*", "idle~", "idle#", "idle!", "idle%", "idle$", "idle@", "idle^", "idle-",
                      "idle+drain", "allocated+drain", "down", "drained", "draining", "reserved", "maint", "future", "unknown", "completing"] {
            let node = SlurmNode(name: "n", state: state, allocatedCPUs: 0, totalCPUs: 64)
            XCTAssertEqual(node.category, .unavailable, state)
        }
        XCTAssertEqual(SlurmNode(name: "n", state: "idle", allocatedCPUs: 0, totalCPUs: 64, reservation: "exam").category, .unavailable)
        XCTAssertEqual(SlurmNode(name: "n", state: "idle", allocatedCPUs: 0, totalCPUs: 64, partitionAvailability: "down").category, .unavailable)
        XCTAssertEqual(SlurmNode(name: "n", state: "idle", allocatedCPUs: 0, totalCPUs: 0).category, .unavailable)
    }

    func testSelectionIncludesJobsRequestedInSeveralPartitions() throws {
        let snapshot = try SlurmParser.parse(frame(nodes: """
        cpu|n01|idle|0/64/0/64||up
        debug|n01|idle|0/64/0/64||up
        """, jobs: """
        100|cpu,debug|training|PENDING|(Priority)|2026-10-20T18:00:00|1000
        101|debug|other|RUNNING|n01|2026-10-20T14:00:00|1000
        102|cpu|no estimate|PENDING|(Resources)|N/A|1000
        103|cpu|running|RUNNING|n02|2026-10-20T14:00:00|1000
        """), selectedPartitions: ["cpu"])
        XCTAssertEqual(snapshot.partitions.map(\.name), ["cpu"])
        XCTAssertEqual(snapshot.availablePartitionNames, ["cpu", "debug"])
        XCTAssertEqual(snapshot.jobs.map(\.id), ["100", "102", "103"])
        XCTAssertEqual(snapshot.jobs[0].expectedStart, "2026-10-20T18:00:00")
        XCTAssertEqual(snapshot.jobs[1].expectedStart, "")
        XCTAssertEqual(snapshot.jobs[2].expectedStart, "")
    }

    func testCombinedQueueCountsOtherUsersButOnlyListsOwnJobs() throws {
        let nodes = """
        cpu|n01|idle|0/64/0/64||up
        debug|n01|idle|0/64/0/64||up
        gpu|n02|idle|0/64/0/64||up
        """
        let jobs = """
        100|cpu|mine|PENDING|Priority|2026-10-20T18:00:00|1000
        101|cpu,debug|theirs|PENDING|Resources|Unknown|2000
        102_[1-100]|cpu,cpu|array|PENDING|Priority|Unknown|2000
        103|cpu|running|RUNNING|n01|2026-10-20T14:00:00|2000
        104|debug|my running job|RUNNING|n01|2026-10-20T14:00:00|1000
        """
        let snapshot = try SlurmParser.parse(frame(nodes: nodes, jobs: jobs))
        XCTAssertEqual(snapshot.partitions.map(\.pendingJobs), [3, 1, 0])
        XCTAssertEqual(snapshot.jobs.map(\.id), ["100", "104"])
        XCTAssertEqual(snapshot.runningJobCount(in: "cpu"), 0)
        XCTAssertEqual(snapshot.runningJobCount(in: "debug"), 1)
        XCTAssertEqual(snapshot.runningJobCount(in: "gpu"), 0)
        XCTAssertEqual(snapshot.jobs.first?.expectedStart, "2026-10-20T18:00:00")
        let filtered = try SlurmParser.parse(frame(nodes: nodes, jobs: jobs), selectedPartitions: ["cpu"])
        XCTAssertEqual(filtered.partitions.map(\.pendingJobs), [3])
        XCTAssertEqual(filtered.jobs.map(\.id), ["100"])
        XCTAssertEqual(filtered.runningJobCount(in: "cpu"), 0)
    }

    func testRunningCountsMatchExactPartitionAndState() throws {
        let snapshot = try SlurmParser.parse(frame(nodes: "", jobs: """
        1|cpu,debug|mine|RUNNING|n01|N/A|1000
        2|cpu-long|mine|RUNNING|n02|N/A|1000
        3|cpu|mine|COMPLETING|n03|N/A|1000
        4|cpu|mine|SUSPENDED|n04|N/A|1000
        """))
        XCTAssertEqual(snapshot.runningJobCount(in: "cpu"), 1)
        XCTAssertEqual(snapshot.runningJobCount(in: "debug"), 1)
        XCTAssertEqual(snapshot.runningJobCount(in: "cpu-long"), 1)
        let failed = try SlurmParser.parse(frame(nodes: "", jobStatus: 1))
        XCTAssertEqual(failed.runningJobCount(in: "cpu"), 0)
    }

    func testInvalidJobOwnersAndPartitionsAreRejected() {
        for job in ["1|,|name|PENDING|Priority|Unknown|1000",
                    "1|cpu|name|PENDING|Priority|Unknown|not-a-uid",
                    "1|cpu|name|PENDING|Priority|Unknown|",
                    "1|cpu|name|PENDING|Priority|Unknown"] {
            XCTAssertThrowsError(try SlurmParser.parse(frame(nodes: "", jobs: job)))
        }
        XCTAssertThrowsError(try SlurmParser.parse(frame(nodes: "", uid: "")))
        // LRZ AI Systems reports some pending jobs with a trailing comma.
        XCTAssertEqual(try SlurmParser.parse(frame(nodes: "", jobs: "1|gpu,|name|PENDING|Priority|Unknown|1000")).jobs.map(\.partition), ["gpu"])
    }

    func testJobNamesAndReasonsMayContainAnyCharacter() throws {
        // MPCDF Viper lists other users' Nextflow tasks named like "nf-STEP_(sample|lane)".
        let viper = record("14206067", "small", "nf-EAGER_MAP_BWA_MEM_(pangenome|HGH-1579_L1)", "RUNNING",
                           "vipc2246", "2026-12-16T22:52:46", "2000")
        // Combined with the LRZ trailing comma, a reason containing "|", and a separator-only name.
        let mine = record("14206068", "small,", "|", "PENDING", "(Held|by admin)", "2026-12-17T08:00:00", "1000")
        // A newline in a name cannot forge a record, framing marker, or trailer: without the tag it is text.
        let forged = record("14206069", "small", "first line\n" + record("14206070", "small", "x", "PENDING",
            "(Priority)", "N/A", "1000", tag: "") + "\n\(SlurmParser.jobMarker)\n\(SlurmParser.jobStatusPrefix)1\n" +
            "\(SlurmParser.endMarker)\nlast\tline\u{1b}", "PENDING", "(Priority)", "N/A", "1000")
        // A trailing "\r" must not swallow the next record; a leading combining mark must not hide the tag.
        let unicode = [record("14206071", "small", "carriage\r", "PENDING", "(Priority)", "N/A", "1000"),
                       record("14206072", "small", "\u{301}accent", "PENDING", "(Prio\u{301})", "N/A", "1000")]
        let snapshot = try SlurmParser.parse(frame(nodes: "small|n01|mixed|32/32/0/64||up",
                                                   rawJobs: ([viper, mine, forged] + unicode).joined(separator: "\n")))
        XCTAssertEqual(snapshot.partitions.first?.pendingJobs, 4)
        XCTAssertNil(snapshot.jobsWarning)
        XCTAssertEqual(snapshot.jobs.map(\.id), ["14206068", "14206069", "14206071", "14206072"])
        XCTAssertEqual(snapshot.jobs[0].name, "|")
        XCTAssertEqual(snapshot.jobs[0].partition, "small")
        XCTAssertEqual(snapshot.jobs[0].reason, "(Held|by admin)")
        XCTAssertEqual(snapshot.jobs[0].expectedStart, "2026-12-17T08:00:00")
        XCTAssertEqual(snapshot.jobs[1].name, "first line 14206070|small|PENDING|N/A|1000|(Priority)x " +
                       "\(SlurmParser.jobMarker) \(SlurmParser.jobStatusPrefix)1 \(SlurmParser.endMarker) last line")
        XCTAssertEqual(snapshot.jobs[2].name, "carriage")
        XCTAssertEqual(snapshot.jobs[3].name, "\u{301}accent")
        XCTAssertEqual(snapshot.jobs[3].reason, "(Prio\u{301})")
    }

    func testQueueRecordsRequireTheirTagAndPlainStructuralFields() throws {
        let job = "1|cpu|name|PENDING|Priority|Unknown|1000"
        for tag in ["", "0123456789abcde", "0123456789ABCDEF", "0123456789abcdeg", "0123456789abcdef0"] {
            XCTAssertThrowsError(try SlurmParser.parse(frame(nodes: "", jobs: job, tag: tag)), tag)
        }
        let t = Self.tag
        for raw in ["1|cpu|PENDING|Unknown|1000|Priority\(t)name",
                    "\(t)1|cpu|PENDING|Unknown|1000|Priority",
                    "\(t)1|cpu|PENDING|Unknown|1000|Priority\(t)name\(t)again",
                    "\(t)1|cpu|PENDING|Unknown|1000\(t)name",
                    record("1\t", "cpu", "name", "PENDING", "Priority", "Unknown", "1000"),
                    record("1", "cpu", "name", "PENDING", "Priority", "Unknown", "1000\u{1b}"),
                    record("1", "cpu", String(repeating: "x", count: 16_384), "PENDING", "Priority", "Unknown", "1000")] {
            XCTAssertThrowsError(try SlurmParser.parse(frame(nodes: "", rawJobs: raw)), raw)
        }
        // A failed squeue still needs our framing, but its partial records are ignored.
        XCTAssertNoThrow(try SlurmParser.parse(frame(nodes: "", rawJobs: "partial", jobStatus: 1)))
        XCTAssertThrowsError(try SlurmParser.parse(frame(nodes: "", jobs: job, jobStatus: 1, tag: "")))
    }

    func testMalformedDataCannotShowMisleadingOccupancy() {
        let malformed = [
            "cpu|n01|idle|0/64/0/63||up",
            "cpu|n01|idle|-1/64/0/63||up",
            "cpu|n01|idle|x/64/0/64||up",
            "cpu|n[01-02]|idle|0/128/0/128||up",
            "cpu|n01|idle|0/64/0/64|up",
            "cpu|n01|idle|0/64/0/64||up\u{1b}",
            "cpu|n01|idle|0/64/0/64||up\ncpu|n01|allocated|64/0/0/64||up"
        ]
        for nodes in malformed { XCTAssertThrowsError(try SlurmParser.parse(frame(nodes: nodes)), nodes) }
        XCTAssertThrowsError(try SlurmParser.parse("Welcome\n" + frame(nodes: "")))
        XCTAssertThrowsError(try SlurmParser.parse(String(repeating: "x", count: 8_388_609)))
        XCTAssertThrowsError(try SlurmParser.parse(frame(nodes: "", jobs: "1|cpu|name|with pipe|PENDING|reason|Unknown")))
    }

    func testCPUCountsRequireExactlyFourValidBoundedIntegers() {
        let malformed = [
            "0/bad/64/0/64", "0//64/0/64", "0/64/0/64/", "/0/64/0/64",
            "0/64/0", "0/64/0/64/0", "0/64//64", "0/64/0/invalid",
            "-1/64/0/63", "0/1000000001/0/1000000001",
            "0/9223372036854775807/1/0", "0/18446744073709551616/0/64",
            "1/64/0/64"
        ]
        for counts in malformed {
            XCTAssertThrowsError(try SlurmParser.parse(frame(nodes: "cpu|n01|idle|\(counts)||up")), counts) { error in
                XCTAssertEqual(error as? SlurmError, .invalidOutput("invalid CPU allocation counts"))
            }
        }
    }

    func testValidCPUCountsRetainZeroAndUpperBound() throws {
        for counts in ["0/0/0/0", "0/1000000000/0/1000000000", "1/2/3/6"] {
            let snapshot = try SlurmParser.parse(frame(nodes: "cpu|n01|mixed|\(counts)||up"))
            XCTAssertEqual(snapshot.partitions.first?.nodes.count, 1)
        }
    }

    func testIdleTotalUsesAnyAvailableSelectedPartition() {
        let snapshot = ClusterSnapshot(partitions: [
            PartitionSnapshot(name: "a-down", nodes: [SlurmNode(name: "n01", state: "idle", allocatedCPUs: 0, totalCPUs: 64, partitionAvailability: "down")]),
            PartitionSnapshot(name: "b-up", nodes: [SlurmNode(name: "n01", state: "idle", allocatedCPUs: 0, totalCPUs: 64)]),
            PartitionSnapshot(name: "c-up", nodes: [SlurmNode(name: "n01", state: "idle", allocatedCPUs: 0, totalCPUs: 64)])
        ], jobs: [])
        XCTAssertEqual(snapshot.uniqueIdleNodeCount, 1)
    }

    func testEmptyVisibleClusterIsValid() throws {
        let snapshot = try SlurmParser.parse(frame(nodes: ""))
        XCTAssertTrue(snapshot.partitions.isEmpty)
        XCTAssertTrue(snapshot.jobs.isEmpty)
    }

    func testJobQueryFailurePreservesNodesAndRejectsPartialJobs() throws {
        let snapshot = try SlurmParser.parse(frame(nodes: "cpu|n01|idle|0/64/0/64||up", jobs: "partial output", jobStatus: 1), stderr: "Access denied")
        XCTAssertEqual(snapshot.partitions.first?.idle, 1)
        XCTAssertTrue(snapshot.jobs.isEmpty)
        XCTAssertTrue(snapshot.jobsWarning?.contains("Access denied") == true)
        XCTAssertNil(snapshot.partitions.first?.pendingJobs)
        XCTAssertNotNil(snapshot.pendingWarning)
    }

    func testRefreshUsesExactlyOneSinfoAndOneSqueueForAllPartitions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sinfo = directory.appendingPathComponent("sinfo")
        let squeue = directory.appendingPathComponent("squeue")
        let calls = directory.appendingPathComponent("calls")
        try """
        #!/bin/sh
        printf 'sinfo %s\\n' "$*" >> "$CALLS"
        printf '%s\\n' 'cpu|n01|idle|0/64/0/64||up'
        """.write(to: sinfo, atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        printf 'squeue %s\\n' "$*" >> "$CALLS"
        for a in "$@"; do case $a in --format=*) f=${a#--format=};; esac; done
        t=${f%%\\%i*}
        printf '%s\\n' "${t}100|cpu|PENDING|Unknown|\(getuid())|Priority${t}mine" \\
            "${t}101|cpu,debug|PENDING|Unknown|\(getuid() + 1)|Resources${t}their|job"
        """.write(to: squeue, atomically: true, encoding: .utf8)
        for file in [sinfo, squeue] { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", SlurmParser.command]
        process.environment = ["PATH": directory.path, "CALLS": calls.path]
        let stdout = Pipe()
        process.standardOutput = stdout
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let snapshot = try SlurmParser.parse(output)
        XCTAssertEqual(snapshot.partitions.first?.pendingJobs, 2)
        XCTAssertEqual(snapshot.jobs.map(\.id), ["100"])
        let queries = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(queries.count, 2)
        XCTAssertTrue(queries[0].hasPrefix("sinfo "))
        let tag = try XCTUnwrap(output.split(separator: "\n").first { $0.hasPrefix(SlurmParser.tagPrefix) }?
            .dropFirst(SlurmParser.tagPrefix.count))
        XCTAssertEqual(tag.count, 16)
        let format = "\(tag)%i|%P|%T|%S|%U|%R\(tag)%j"
        XCTAssertEqual(queries[1], "squeue --local --start --states=all --noheader --format=\(format)")
    }

    func testRemoteScriptFramingAndFailureWithRealShell() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sinfo = directory.appendingPathComponent("sinfo")
        let squeue = directory.appendingPathComponent("squeue")
        try "#!/bin/sh\nprintf '%s\\n' 'cpu|n01|idle|0/64/0/64||up'\n".write(to: sinfo, atomically: true, encoding: .utf8)
        try "#!/bin/sh\necho 'Unsupported start prediction' >&2\nexit 1\n".write(to: squeue, atomically: true, encoding: .utf8)
        for file in [sinfo, squeue] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", SlurmParser.command]
        process.environment = ["PATH": directory.path]
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout; process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errors = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let snapshot = try SlurmParser.parse(output, stderr: errors)
        XCTAssertEqual(snapshot.partitions.first?.idle, 1)
        XCTAssertTrue(snapshot.jobsWarning?.contains("Unsupported start prediction") == true)
        XCTAssertNil(snapshot.partitions.first?.pendingJobs)
        XCTAssertNotNil(snapshot.pendingWarning)
    }
}
