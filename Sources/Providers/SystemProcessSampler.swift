import Foundation
import Darwin

/// One process's load, as Activity Monitor lists it.
struct ProcessLoad: Equatable, Sendable {
    let pid: pid_t
    let name: String
    /// Percent of one core, the way Activity Monitor's CPU column writes it.
    /// A multi-threaded process can read above 100.
    let cpuPercent: Double
    let residentBytes: UInt64
}

/// The arithmetic behind the process list, apart from the kernel calls.
enum ProcessLoadMath {
    /// A process's cumulative CPU time in nanoseconds, its resident memory and
    /// its name, from one reading.
    struct Reading: Equatable, Sendable {
        let cpuNanoseconds: UInt64
        let residentBytes: UInt64
        let name: String
    }

    /// The busiest processes between two readings, highest CPU first. A process
    /// seen on one side only (it started or quit) is left out, and so is one
    /// that used no CPU at all in the span.
    static func top(before: [pid_t: Reading], after: [pid_t: Reading],
                    elapsedNanoseconds: UInt64, count: Int) -> [ProcessLoad] {
        guard elapsedNanoseconds > 0, count > 0 else { return [] }
        var loads: [ProcessLoad] = []
        for (pid, end) in after {
            guard let start = before[pid], end.cpuNanoseconds >= start.cpuNanoseconds else { continue }
            let used = end.cpuNanoseconds - start.cpuNanoseconds
            guard used > 0 else { continue }
            loads.append(ProcessLoad(
                pid: pid,
                name: end.name,
                cpuPercent: Double(used) / Double(elapsedNanoseconds) * 100,
                residentBytes: end.residentBytes))
        }
        loads.sort { $0.cpuPercent != $1.cpuPercent ? $0.cpuPercent > $1.cpuPercent : $0.pid < $1.pid }
        return Array(loads.prefix(count))
    }
}

/// Samples the CPU per core and the busiest processes. Holds the previous
/// reading, so each call answers for the time since the one before it; the
/// first call has nothing to compare and answers with no rates.
///
/// Process CPU time comes from libproc in Mach absolute-time units. On Apple
/// Silicon, which is the M1 this is tuned for, those are not nanoseconds
/// (125/3 on the M1), so they are converted with the timebase first.
actor SystemProcessSampler {
    struct Snapshot: Sendable {
        /// Busy share 0...1 of each logical CPU since the last call. Empty on
        /// the first call.
        let cores: [Double]
        /// The busiest processes since the last call, highest CPU first.
        let processes: [ProcessLoad]
    }

    /// How many processes the card lists.
    static let processCount = 5

    private var previousProcesses: [pid_t: ProcessLoadMath.Reading] = [:]
    private var previousCoreTicks: [[UInt32]]?
    private var previousUptime: UInt64?
    private let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    func sample() -> Snapshot {
        let uptime = DispatchTime.now().uptimeNanoseconds
        let coreTicks = Self.coreTicks()
        let readings = processReadings()

        var cores: [Double] = []
        if let coreTicks, let previousCoreTicks, previousCoreTicks.count == coreTicks.count {
            cores = zip(previousCoreTicks, coreTicks).map {
                SystemMetricMath.busyFraction(from: $0, to: $1) ?? 0
            }
        }

        var processes: [ProcessLoad] = []
        if let previousUptime, !previousProcesses.isEmpty {
            processes = ProcessLoadMath.top(before: previousProcesses, after: readings,
                                            elapsedNanoseconds: uptime - previousUptime,
                                            count: Self.processCount)
        }

        previousProcesses = readings
        previousUptime = uptime
        if let coreTicks { previousCoreTicks = coreTicks }
        return Snapshot(cores: cores, processes: processes)
    }

    /// Every process this user can read, with its cumulative CPU time in
    /// nanoseconds. Processes owned by others refuse the call and are skipped.
    private func processReadings() -> [pid_t: ProcessLoadMath.Reading] {
        // Ask for the size first, then fill a buffer that fits.
        let needed = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard needed > 0 else { return [:] }
        var pids = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.size + 32)
        let filled = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count))
        }
        let count = Int(filled) / MemoryLayout<pid_t>.size

        var readings: [pid_t: ProcessLoadMath.Reading] = [:]
        readings.reserveCapacity(count)
        for pid in pids.prefix(count) where pid > 0 {
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { continue }
            let ticks = info.pti_total_user &+ info.pti_total_system
            let nanoseconds = ticks &* UInt64(timebase.numer) / UInt64(timebase.denom)

            var nameBuffer = [CChar](repeating: 0, count: 256)
            proc_name(pid, &nameBuffer, UInt32(nameBuffer.count))
            let name = String(cString: nameBuffer)

            readings[pid] = ProcessLoadMath.Reading(
                cpuNanoseconds: nanoseconds,
                residentBytes: info.pti_resident_size,
                name: name.isEmpty ? "pid \(pid)" : name)
        }
        return readings
    }

    /// The cumulative ticks of every logical CPU as (user, system, idle, nice).
    private static func coreTicks() -> [[UInt32]]? {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                  &cpuCount, &info, &infoCount) == KERN_SUCCESS,
              let info
        else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }

        let states = Int(CPU_STATE_MAX)
        return (0..<Int(cpuCount)).map { cpu in
            (0..<states).map { state in UInt32(bitPattern: info[cpu * states + state]) }
        }
    }
}
