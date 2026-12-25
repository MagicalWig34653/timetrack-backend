import Foundation
import Fluent
import XCTVapor
@testable import TimetrackKit

extension AuthTests {
    func testStatisticsRejectDatesOutsideTheSupportedYears() async throws {
        try await withApp { app, auth in
            let (owner, _) = try await registered(auth, db: app.db)
            try await timeRequest(app, owner, .POST, "work-models", modelBody(), status: .created)
            for query in ["from=9999-01-01&to=9999-12-31", "from=1969-01-01&to=1969-12-31"] {
                try await timeRequest(app, owner, .GET, "time/statistics?granularity=month&" + query, status: .badRequest)
            }
        }
    }

    /// Reading a day does not create anything, so it is not limited; it must still answer.
    func testReadingTheLastCalendarDayAnswers() async throws {
        try await withApp { app, auth in
            let (owner, _) = try await registered(auth, db: app.db)
            var model = modelBody()
            model["fixedBreaks"] = [["start": "12:00", "end": "12:30"]]
            try await timeRequest(app, owner, .POST, "work-models", model, status: .created)
            try await timeRequest(app, owner, .GET, "time/days/9999-12-31")
        }
    }

    func testBookingsRejectDatesOutsideTheSupportedYears() async throws {
        try await withApp { app, auth in
            let (owner, _) = try await registered(auth, db: app.db)
            for start in ["0001-01-01", "9999-01-01"] {
                try await timeRequest(app, owner, .POST, "work-models", modelBody(start), status: .badRequest)
                try await timeRequest(app, owner, .POST, "time/account/adjustments",
                    ["kind": "correction", "date": start, "seconds": 60, "reason": "Out of range"], status: .badRequest)
                try await timeRequest(app, owner, .POST, "time/segments",
                    segmentBody(start + "T08:00:00Z", start + "T09:00:00Z"), status: .badRequest)
            }
            let model = try resourceID(await timeRequest(app, owner, .POST, "work-models", modelBody(), status: .created))
            try await timeRequest(app, owner, .PUT, "work-models/" + model, modelBody("0001-01-01"), status: .badRequest,
                                  extra: ["If-Match": "1"])
        }
    }

    func testImportReportsDatesOutsideTheSupportedYearsAsRowErrors() async throws {
        try await withApp { app, auth in
            let context = try await importSetup(app, auth)
            let id = try await importJob(app, context, "Datum;Beginn;Ende\n01.01.0001;08:00;09:00\n03.11.2026;08:00;09:00\n")
            let preview = try object(await api(app, context, .PUT, "imports/\(id)/mapping", importMapping()))
            XCTAssertEqual(preview["valid"] as? Int, 1)
            XCTAssertEqual((preview["errors"] as? [[String: Any]])?.compactMap { $0["code"] as? String }, ["date_invalid"])
        }
    }

    /// Every sheet stays within the row limit; only the sum over the file is too large.
    func testImportLimitsTheCellsOfAWholeWorkbook() async throws {
        try await withApp { app, auth in
            let context = try await importSetup(app, auth)
            let row = Array(repeating: TestCell.empty, count: ImportLimits.maxColumns - 1) + [.num("1", style: 0)]
            let sheet = Array(repeating: row, count: 1500)
            let data = try TestXLSX.build(sheets: (1...4).map { ("Sheet\($0)", sheet) })
            try await importUpload(app, context, "wide.xlsx", data, .payloadTooLarge)
        }
    }

    func testDisablingOrDemotingAnAdminRevokesTheirOpenInvitations() async throws {
        try await withApp { app, auth in
            let (admin, _) = try await registered(auth, db: app.db)
            for (handle, change) in [("disabled", ["state": "disabled"]), ("demoted", ["role": "member"])] {
                let other = try await second(app, auth, admin, handle: handle)
                other.account.role = .admin; try await other.account.update(on: app.db)
                let open = try await auth.createInvitation(.init(), context: other, on: app.db)
                let kept = try await auth.createInvitation(.init(), context: admin, on: app.db)
                try await api(app, admin, .PATCH, "admin/accounts/\(try other.account.requireID())", change)
                await expect("not_found") { _ = try await auth.invitation(open.token!, on: app.db) }
                _ = try await auth.invitation(kept.token!, on: app.db)
            }
        }
    }
}
