import Foundation

/// Internal web API contract observed in the published Reflex 1.3.6 client.
/// No third-party code is executed or embedded. Live authenticated validation remains required.
enum FlexAPI {
    // Only the leave block type represented in the existing API fixtures is recognized.
    private static let timedLeaveType = "ANNUAL_TIME_OFF"
    static let identityPath = "/api/v2/workspace/users/me/workspace-users"

    static func schedulePath(userID: String, now: Date, calendar: Calendar = .current) -> String {
        let today = calendar.startOfDay(for: now)
        let offset = (calendar.component(.weekday, from: today) + 5) % 7
        let monday = calendar.date(byAdding: .day, value: -offset, to: today)!
        let friday = calendar.date(byAdding: .day, value: 4, to: monday)!
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        var parts = URLComponents()
        parts.path = "/api/v3/time-tracking/users/\(userID)/work-schedules"
        parts.queryItems = [
            URLQueryItem(name: "from", value: formatter.string(from: monday)),
            URLQueryItem(name: "to", value: formatter.string(from: friday)),
            URLQueryItem(name: "timezone", value: calendar.timeZone.identifier)
        ]
        return parts.string!
    }

    struct ClockStatus: Decodable {
        struct Day: Decodable {
            struct Record: Decodable {
                struct Time: Decodable { let timeStamp: Double }
                let blockTimeFrom: Time
                let blockTimeTo: Time
                let workFormType: String
                let eventStatus: String
            }
            let date: String
            let workRecords: [Record]
        }

        struct Ongoing: Decodable {
            struct StartRecord: Decodable { let targetTime: Double }
            let startRecord: StartRecord?
        }

        private enum CodingKeys: String, CodingKey {
            case targetDate, onGoingRecordPack, targetDayWorkSchedule
        }

        let targetDate: String
        let isWorking: Bool
        let ongoing: Ongoing?
        let targetDayWorkSchedule: Day?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            targetDate = try container.decode(String.self, forKey: .targetDate)
            guard container.contains(.onGoingRecordPack) else {
                throw DecodingError.keyNotFound(CodingKeys.onGoingRecordPack,
                    .init(codingPath: decoder.codingPath, debugDescription: "Missing work status"))
            }
            isWorking = try !container.decodeNil(forKey: .onGoingRecordPack)
            ongoing = try container.decodeIfPresent(Ongoing.self, forKey: .onGoingRecordPack)
            targetDayWorkSchedule = isWorking ? nil : try container.decodeIfPresent(Day.self, forKey: .targetDayWorkSchedule)
        }

        func clockInDate(now: Date, calendar: Calendar = .current) -> Date? {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            guard targetDate == formatter.string(from: now) else { return nil }

            let timestamp: Double?
            if isWorking {
                timestamp = ongoing?.startRecord?.targetTime
            } else {
                guard targetDayWorkSchedule?.date == targetDate,
                      completedRecord(userID: "", now: now, calendar: calendar) != nil else { return nil }
                timestamp = targetDayWorkSchedule?.workRecords
                    .filter { $0.workFormType == "WORK" }
                    .map { $0.blockTimeFrom.timeStamp }.min()
            }
            guard let timestamp, timestamp.isFinite else { return nil }
            let date = Date(timeIntervalSince1970: timestamp / 1000)
            guard calendar.isDate(date, inSameDayAs: now), date <= now else { return nil }
            return date
        }

        func completedRecord(userID: String, now: Date, calendar: Calendar = .current) -> FlexWorkRecord? {
            let date = calendar.startOfDay(for: now)
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            let today = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
            guard !isWorking, targetDate == today, let day = targetDayWorkSchedule, day.date == today,
                  !day.workRecords.isEmpty else { return nil }
            // Keep approved timed leave separate from actual work and breaks.
            var work: [Range<Double>] = [], rest: [Range<Double>] = [], leave: [Range<Double>] = []
            for record in day.workRecords {
                let start = record.blockTimeFrom.timeStamp
                let end = record.blockTimeTo.timeStamp
                guard record.eventStatus == "CONFIRMED", start.isFinite, end.isFinite,
                      start >= date.timeIntervalSince1970 * 1000, end > start,
                      end <= now.timeIntervalSince1970 * 1000 else { return nil }
                switch record.workFormType {
                case "WORK": work.append(start..<end)
                case "REST": rest.append(start..<end)
                case FlexAPI.timedLeaveType: leave.append(start..<end)
                default: return nil
                }
            }
            guard !work.isEmpty else { return nil }
            let credit = FlexAPI.partialLeave(from: leave)
            guard leave.isEmpty || credit != nil else { return nil }
            return FlexWorkRecord(date: date, minutes: FlexAPI.netMinutes(work: work, rest: rest + leave),
                                  accountID: userID, leaveType: credit)
        }
    }

    struct Identity: Decodable {
        struct Current: Decodable {
            struct User: Decodable { let userIdHash: String; let customerIdHash: String }
            let user: User
        }
        let currentUser: Current
    }

    struct Schedules: Decodable {
        struct Day: Decodable {
            struct DayOff: Decodable { let type: String }
            struct Block: Decodable {
                struct Value: Decodable {
                    struct Timestamp: Decodable { let timestamp: Double }
                    let allDay: Bool
                    let startTimestamp: Timestamp?
                    let endTimestampExclusive: Timestamp?
                }
                let type: String
                let value: Value
            }
            let date: String
            let dayOffs: [DayOff]
            let timeBlocks: [Block]
        }
        let userIdHash: String
        let dailySchedules: [Day]
    }

    static func records(from data: Data, userID: String, now: Date,
                        calendar: Calendar = .current) throws -> [FlexWorkRecord] {
        try report(from: data, userID: userID, now: now, calendar: calendar).records
    }

    struct Report {
        let records: [FlexWorkRecord]
        let receivedDays: Int
        let excluded: [String]
        var diagnostic: String {
            (["수신 \(receivedDays)일 · 가져오기 \(records.count)일"] + excluded).joined(separator: "\n")
        }
    }

    static func report(from data: Data, userID: String, now: Date,
                       calendar: Calendar = .current) throws -> Report {
        let response = try JSONDecoder().decode(Schedules.self, from: data)
        guard response.userIdHash == userID else { throw Failure.identityMismatch }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        var records: [FlexWorkRecord] = []
        var excluded: [String] = []
        for day in response.dailySchedules {
            let label = String(day.date.prefix(10))
            guard let date = formatter.date(from: day.date), formatter.string(from: date) == day.date else {
                excluded.append("\(label): 날짜 형식 미지원"); continue
            }
            guard FlexImportScope.index(for: date, now: now, calendar: calendar) != nil else {
                excluded.append("\(label): 이번 주의 오늘 이전 평일이 아님"); continue
            }
            guard !day.timeBlocks.isEmpty else {
                excluded.append("\(label): 근무 구간 없음"); continue
            }
            let unknown = Set(day.timeBlocks.map(\.type)).subtracting(["WORK", "REST", timedLeaveType])
            guard unknown.isEmpty else {
                excluded.append("\(label): 미지원 근무유형 \(unknown.sorted().map { String($0.prefix(60)) }.joined(separator: ", "))"); continue
            }
            let nextDay = calendar.date(byAdding: .day, value: 1, to: date)!
            // Keep approved timed leave separate from actual work and breaks.
            var work: [Range<Double>] = [], rest: [Range<Double>] = [], leave: [Range<Double>] = []
            var valid = true
            for block in day.timeBlocks {
                guard !block.value.allDay,
                      let start = block.value.startTimestamp?.timestamp,
                      let end = block.value.endTimestampExclusive?.timestamp,
                      start.isFinite, end.isFinite, end > start,
                      start >= date.timeIntervalSince1970 * 1000,
                      end <= nextDay.timeIntervalSince1970 * 1000 else { valid = false; break }
                switch block.type {
                case "REST": rest.append(start..<end)
                case timedLeaveType: leave.append(start..<end)
                default: work.append(start..<end)
                }
            }
            guard valid else {
                excluded.append("\(label): 종일/시각 누락/날짜 경계 밖 구간"); continue
            }
            guard !work.isEmpty else {
                excluded.append("\(label): WORK 구간 없음"); continue
            }
            let credit = partialLeave(from: leave)
            // Day-off metadata alone has no duration and cannot establish a leave credit.
            guard leave.isEmpty ? day.dayOffs.isEmpty : credit != nil else {
                let types = Set(day.dayOffs.map(\.type)).sorted().map { String($0.prefix(60)) }
                let detail = types.isEmpty ? "" : " (\(types.joined(separator: ", ")))"
                excluded.append("\(label): 휴무/휴가 인정시간 확인 불가\(detail)"); continue
            }
            let minutes = netMinutes(work: work, rest: rest + leave)
            guard (0...24 * 60).contains(minutes) else {
                excluded.append("\(label): 하루 범위를 초과한 근무시간"); continue
            }
            records.append(FlexWorkRecord(date: date, minutes: minutes, accountID: userID,
                                          leaveType: credit ?? LeaveType.none))
        }
        guard Set(records.map(\.date)).count == records.count else { throw Failure.duplicateDate }
        return Report(records: records, receivedDays: response.dailySchedules.count, excluded: excluded)
    }

    // Merge repeated or overlapping blocks before mapping the supported partial-day credits.
    private static func partialLeave(from intervals: [Range<Double>]) -> LeaveType? {
        let duration = merged(intervals).reduce(0.0) { $0 + ($1.upperBound - $1.lowerBound) }
        switch duration {
        case 7_200_000: return .halfHalf
        case 14_400_000: return .half
        default: return nil
        }
    }

    private static func netMinutes(work: [Range<Double>], rest: [Range<Double>]) -> Int {
        let working = merged(work), breaks = merged(rest)
        let gross = working.reduce(0.0) { $0 + $1.upperBound - $1.lowerBound }
        let overlap = working.reduce(0.0) { sum, work in
            sum + breaks.reduce(0.0) { $0 + max(0, min(work.upperBound, $1.upperBound) - max(work.lowerBound, $1.lowerBound)) }
        }
        return Int(((gross - overlap) / 60_000).rounded(.down))
    }

    private static func merged(_ intervals: [Range<Double>]) -> [Range<Double>] {
        var result: [Range<Double>] = []
        for interval in intervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let previous = result.last, interval.lowerBound <= previous.upperBound {
                result[result.count - 1] = previous.lowerBound..<max(previous.upperBound, interval.upperBound)
            } else { result.append(interval) }
        }
        return result
    }

    enum Failure: Error { case identityMismatch, duplicateDate }
}
