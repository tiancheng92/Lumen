import Foundation

extension Integration {
    @MainActor static func testWorkdayCalendar(_ store: Store) async throws {
        func day(_ date: String) -> Date { try! Date.ISO8601FormatStyle().parse(date + "T00:00:00+08:00") }
        var requests = [Int]()
        let service = WorkdayCalendar(store: store) { year in
            requests.append(year)
            guard year == 2027 else { throw URLError(.notConnectedToInternet) }
            return Data("""
                {"year":2027,"papers":["test"],"days":[
                    {"date":"2026-12-31","isOffDay":true},{"date":"2027-01-02","isOffDay":false}]}
                """.utf8)
        }
        let december = day("2026-12-31")
        precondition(service.isWorkday(day("2026-01-04")) == true)
        precondition(service.isWorkday(day("2026-02-17")) == false)
        precondition(service.isWorkday(day("2026-09-20")) == true)
        precondition(service.isWorkday(day("2026-10-01")) == false)
        precondition(service.isWorkday(december) == true)
        precondition(service.status(on: december) == "今天是工作日 · 内置日历")
        precondition(service.status(on: day("2027-01-02")) == "今天是休息日 · 内置日历")
        var shift = AttendanceSchedule()
        shift.since = day("2026-12-26")
        for date in ["2026-12-26", "2027-01-01", "2027-02-05", "2027-04-05", "2027-05-05",
                     "2027-06-09", "2027-09-15", "2027-10-07"] {
            _ = shift.advance(at: day(date) + 19 * 3600, isWorkday: service.isWorkday)
            precondition(shift.pending.isEmpty)
        }
        for date in ["2027-01-31", "2027-02-14", "2027-05-08", "2027-09-26", "2027-10-09"] {
            let sundayOrSaturday = day(date)
            precondition(service.status(on: sundayOrSaturday) == "今天调休补班 · 内置日历")
            _ = shift.advance(at: sundayOrSaturday + 19 * 3600, isWorkday: service.isWorkday)
            precondition(shift.pending.map(\.leaving) == [false, true])
            shift.pending.removeAll()
        }

        var changes = 0
        service.refresh(around: december) { changes += 1 }
        service.refresh(around: december) { preconditionFailure("Duplicate request") }
        for _ in 0..<100 where changes < 2 { try await Task.sleep(for: .milliseconds(5)) }
        precondition(changes == 2 && requests.sorted() == [2026, 2027])
        precondition(service.status(on: december) == "今天是休息日")
        precondition(service.status(on: day("2027-01-02")) == "今天调休补班")
        service.refresh(around: december) { preconditionFailure("Unexpected immediate retry") }
        let restored = WorkdayCalendar(store: store) { year in
            Data(#"{"year":\#(year),"papers":["test"],"days":[{"date":"2027-02-30","isOffDay":true}]}"#.utf8)
        }
        precondition(restored.isWorkday(december) == false)
        restored.refresh(around: day("2027-01-02")) { changes += 1 }
        service.refresh(around: day("2028-01-03")) { changes += 1 }
        precondition(service.isWorkday(day("2028-01-03")) == nil)
        precondition(service.status(on: day("2028-01-03")) == "正在查询工作日日历…")
        for _ in 0..<100 where changes < 4 { try await Task.sleep(for: .milliseconds(5)) }
        precondition(changes == 4 && requests.sorted() == [2026, 2027, 2028])
        precondition(restored.isWorkday(day("2027-01-02")) == true)
        precondition(service.isWorkday(day("2028-01-03")) == true)
        precondition(service.isWorkday(day("2028-01-08")) == false)
        precondition(service.status(on: day("2028-01-08")) == "今天是休息日 · 暂按周一至周五")
        service.refresh(around: day("2029-02-01")) { preconditionFailure("Canceled refresh") }
        service.stop()
        await Task.yield()
        precondition(service.isWorkday(day("2029-02-01")) == nil)
        print("Beijing workdays, cross-year adjustments, offline fallback and SQLite cache OK")
    }
}
