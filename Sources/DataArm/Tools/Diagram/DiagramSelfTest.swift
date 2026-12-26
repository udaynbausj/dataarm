import AppKit
import DataArmCore

/// `--selftest-diagram [--diagram-out <dir>]`: loads dataarm_shop and a generated 500-table scratch schema from the Docker
/// database (port 33306 only), lays them out, draws frames off screen and prints PASS / FAIL and timings.
/// No window is made and nothing comes to the front.
@MainActor
enum DiagramSelfTest {
    private static var failures = 0

    static func run() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task {
            await runAll()
            print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
            fflush(stdout)
            exit(failures == 0 ? 0 : 1)
        }
        NSApplication.shared.run()
    }

    private static func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if ok { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) \(detail())") }
        fflush(stdout)
    }

    private static func ms(_ since: CFTimeInterval) -> String { String(format: "%.1f ms", (CACurrentMediaTime() - since) * 1000) }

    /// Draws one frame of `scene` into a retina-sized bitmap, as the canvas would. Returns the bitmap.
    @discardableResult
    static func frame(_ scene: DiagramScene, cache: DiagramBoxCache, size: CGSize, scale: CGFloat, offset: CGPoint,
                      dark: Bool, zooming: Bool = false) -> CGImage? {
        let backing: CGFloat = 2
        guard let ctx = CGContext(data: nil, width: Int(size.width * backing), height: Int(size.height * backing), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: size.height * backing)
        ctx.scaleBy(x: backing, y: -backing)
        let saved = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        appearance.performAsCurrentDrawingAppearance {
            DiagramRenderer.draw(scene: scene, ctx: ctx, area: CGRect(origin: .zero, size: size), scale: scale, offset: offset,
                                 backing: backing, cache: cache, dark: dark, time: 0, zooming: zooming)
        }
        NSGraphicsContext.current = saved
        return ctx.makeImage()
    }

    static func writePNG(_ image: CGImage, to url: URL) {
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
    }

    private static func runAll() async {
        let args = CommandLine.arguments
        let out = args.firstIndex(of: "--diagram-out").map { URL(fileURLWithPath: args[$0 + 1], isDirectory: true) }
        if let out { try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
        let profile = ConnectionProfile(name: "selftest", group: nil, environment: .local, color: .green,
                                        host: "127.0.0.1", port: 33306, user: "root", database: "dataarm_shop",
                                        tls: .preferred, readOnly: false)
        let session = Session(profile: profile, password: "dataarm")
        do { try await session.open() } catch {
            check(false, "connect to Docker MySQL", error.dataArmMessage)
            return
        }
        await shop(session, out: out)
        await virtualKeys(session, out: out)
        await big(session, out: out)
        await session.close()
    }

    private static func overlaps(_ scene: DiagramScene) -> Int {
        let rects = scene.tables.compactMap { scene.rect(of: $0.name) }
        var n = 0
        for i in rects.indices { for j in (i + 1)..<max(rects.count, i + 1) where rects[i].intersects(rects[j]) { n += 1 } }
        return n
    }

    private static func shop(_ session: Session, out: URL?) async {
        do {
            let model = try await DiagramModel.load(session: session, database: "dataarm_shop")
            let scene = DiagramScene(model: model, state: DiagramSavedState())
            check(overlaps(scene) == 0, "shop boxes do not overlap")
            check(scene.relations.filter { $0.fromTable == "orders" }.count == 2, "orders has two relations")
            let routed = scene.relations.indices.filter { scene.routes[$0] != nil }
            check(routed.count == scene.relations.count && !routed.isEmpty, "every relation is routed", "\(routed.count)/\(scene.relations.count)")
            let cache = DiagramBoxCache()
            for dark in [true, false] {
                let size = CGSize(width: 1100, height: 700)
                let fit = scene.contentBounds
                let img = frame(scene, cache: cache, size: size, scale: 1, offset: CGPoint(x: 40 - fit.minX, y: 40 - fit.minY), dark: dark)
                check(img != nil, "shop frame renders (\(dark ? "dark" : "light"))")
                if let out, let img { writePNG(img, to: out.appendingPathComponent("shop-\(dark ? "dark" : "light").png")) }
            }
            let appearance = NSAppearance(named: .darkAqua)!
            let png = DiagramExporter.png(scene: scene, scale: 2, appearance: appearance)
            let pdf = DiagramExporter.pdf(scene: scene, appearance: appearance)
            check((png?.count ?? 0) > 1000, "PNG export has data")
            check(pdf.map { $0.starts(with: Array("%PDF".utf8)) } == true, "PDF export is a PDF")
            if let out { try? png?.write(to: out.appendingPathComponent("export.png")); try? pdf?.write(to: out.appendingPathComponent("export.pdf")) }
        } catch { check(false, "shop diagram", error.dataArmMessage) }
    }

    /// A scratch schema with no declared keys and conventional names.
    static let virtualDDL = [
        "CREATE TABLE account (id BIGINT UNSIGNED PRIMARY KEY, name VARCHAR(40))",
        "CREATE TABLE currency_rate (id INT PRIMARY KEY, rate DECIMAL(10,4))",
        "CREATE TABLE ledger_entry (id BIGINT PRIMARY KEY, account_id BIGINT UNSIGNED, currency_rate_id INT, note_ref INT, amount DECIMAL(10,2))",
        "CREATE TABLE category (id INT PRIMARY KEY, label VARCHAR(40))",
        "CREATE TABLE item (id INT PRIMARY KEY, category_id INT, parent_item_id INT, value_id INT)",
        "CREATE TABLE audit_blob (id INT PRIMARY KEY, body TEXT)",
    ]

    private static func virtualKeys(_ session: Session, out: URL?) async {
        let db = "dataarmvfk_\(UUID().uuidString.prefix(8).lowercased())"
        guard let conn = try? await session.makeQueryConnection() else { check(false, "vfk scratch connection"); return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vfk-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            _ = try await conn.run("CREATE DATABASE `\(db)`", askedBy: .person)
            for ddl in virtualDDL { _ = try await conn.run(ddl.replacingOccurrences(of: "CREATE TABLE ", with: "CREATE TABLE `\(db)`."), askedBy: .person) }
            func ddlSnapshot() async throws -> String {
                var all = ""
                for t in ["account", "currency_rate", "ledger_entry", "category", "item", "audit_blob"] {
                    let r = try await conn.run("SHOW CREATE TABLE `\(db)`.`\(t)`")
                    all += r.rows.first.map { "\($0)" } ?? ""
                }
                return all
            }
            let before = try await ddlSnapshot()
            let model = try await DiagramModel.load(session: session, database: db)
            check(model.relations.isEmpty, "vfk scratch schema declares no foreign keys")
            let g = VirtualKeyGuesser.analyse(model: model)
            func find(_ t: String, _ c: String) -> GuessedRelation? { g.guesses.first { $0.fromTable == t && $0.fromColumn == c } }
            check(find("ledger_entry", "account_id")?.confidence == .high && find("ledger_entry", "account_id")?.toTable == "account", "account_id -> account is HIGH")
            check(find("ledger_entry", "currency_rate_id")?.confidence == .high, "currency_rate_id -> currency_rate is HIGH")
            check(find("item", "category_id")?.confidence == .high, "category_id -> category is HIGH")
            check(find("item", "parent_item_id")?.confidence == .medium && find("item", "parent_item_id")?.toTable == "item", "parent_item_id -> item is MEDIUM")
            check(find("item", "value_id") == nil, "value_id is not guessed (no table ends in value)")
            check(find("ledger_entry", "note_ref") == nil, "note_ref is not guessed")

            let store = DiagramStateStore(directory: dir), id = UUID()
            var scene = DiagramScene(model: model, state: store.load(connection: id, database: db))
            check(scene.guessedCount == 4, "four guessed links shown by default", "\(scene.guessedCount)")
            let linked = Set(scene.relations.flatMap { [$0.fromTable, $0.toTable] })
            check(linked == ["account", "currency_rate", "ledger_entry", "category", "item"], "linked tables are exactly the guessed ones", "\(linked)")
            check(["account", "ledger_entry", "currency_rate"].allSatisfy { scene.origins[$0] != nil } && scene.origins["audit_blob"].map { $0.y > scene.origins["ledger_entry"]!.y } == true,
                  "unlinked table sits below the linked groups")
            check(overlaps(scene) == 0, "vfk boxes do not overlap")
            scene.state.guessLevel = .high; scene.linkChanged()
            check(scene.guessedCount == 3, "High only hides the medium self link")
            scene.state.guessLevel = .highAndMedium; scene.linkChanged()
            // Reject one, confirm one, add one by hand; reload from disk.
            let rejected = scene.relations.first { $0.fromTable == "item" && $0.fromColumns == ["category_id"] }!
            scene.reject(rejected)
            scene.confirm(scene.relations.first { $0.fromTable == "ledger_entry" && $0.fromColumns == ["account_id"] }!)
            scene.addManual(from: ("ledger_entry", "note_ref"), to: ("category", "id"))
            store.save(scene.state, connection: id, database: db)
            scene = DiagramScene(model: model, state: store.load(connection: id, database: db))
            check(!scene.relations.contains { $0.fromTable == "item" && $0.fromColumns == ["category_id"] }, "rejected guess stays gone after reload")
            check(scene.relations.contains { $0.fromColumns == ["account_id"] && { if case .confirmed = $0.source { return true }; return false }($0) }, "confirmed link persists")
            check(scene.relations.contains { $0.fromColumns == ["note_ref"] && $0.source == .manual }, "manual link persists")
            scene.replace(model: model)
            check(scene.relations.contains { $0.source == .manual } && !scene.relations.contains { $0.fromColumns == ["category_id"] }, "state survives a refresh")
            if let out {
                let cache = DiagramBoxCache()
                for dark in [true, false] {
                    let b = scene.contentBounds
                    if let img = frame(scene, cache: cache, size: CGSize(width: 1000, height: 640), scale: 1, offset: CGPoint(x: 40 - b.minX, y: 40 - b.minY), dark: dark) {
                        writePNG(img, to: out.appendingPathComponent("vfk-\(dark ? "dark" : "light").png"))
                    }
                }
            }
            check(try await ddlSnapshot() == before, "table DDL unchanged")
            let c = try await conn.run("SELECT COUNT(*) FROM information_schema.TABLE_CONSTRAINTS WHERE TABLE_SCHEMA = '\(db)' AND CONSTRAINT_TYPE = 'FOREIGN KEY'")
            check("\(c.rows.first?.first.map { "\($0)" } ?? "")".contains("0") && !"\(c.rows.first?.first.map { "\($0)" } ?? "")".contains("1"), "no constraint was written to the database")
            _ = try? await conn.run("DROP DATABASE `\(db)`", askedBy: .person)
        } catch {
            _ = try? await conn.run("DROP DATABASE IF EXISTS `\(db)`", askedBy: .person)
            check(false, "virtual keys", error.dataArmMessage)
        }
        await conn.close()
    }

    private static func big(_ session: Session, out: URL?) async {
        let db = "dataarm_diag_\(UUID().uuidString.prefix(8).lowercased())"
        guard let conn = try? await session.makeQueryConnection() else { check(false, "scratch connection"); return }
        do {
            _ = try await conn.run("CREATE DATABASE `\(db)`", askedBy: .person)
            for i in 0..<500 {
                let cols = (1..<20).map { "c\($0) INT NULL COMMENT 'col \($0)'" }.joined(separator: ", ")
                // A tree of foreign keys, so there is something to lay out; every fifth table stands alone.
                let fk = (i == 0 || i % 5 == 0) ? "" : ", p BIGINT UNSIGNED NULL, KEY (p), FOREIGN KEY (p) REFERENCES t\(i - 1 - (i * 7) % min(i, 9))(id)"
                _ = try await conn.run("CREATE TABLE `\(db)`.t\(i) (id BIGINT UNSIGNED PRIMARY KEY, \(cols)\(fk))", askedBy: .person)
            }
            var t = CACurrentMediaTime()
            let model = try await DiagramModel.load(session: session, database: db)
            print("load 500 tables / \(model.tables.reduce(0) { $0 + $1.columns.count }) columns: \(ms(t))")
            check(model.tables.count == 500, "500 tables loaded")
            t = CACurrentMediaTime()
            let scene = DiagramScene(model: model, state: DiagramSavedState())
            print("measure + layout + route (scene build): \(ms(t))")
            check(overlaps(scene) == 0, "500 boxes do not overlap")
            let cache = DiagramBoxCache()
            let size = CGSize(width: 1400, height: 900)
            let b = scene.contentBounds
            // Fitted.
            let fitScale = min(size.width / b.width, size.height / b.height)
            t = CACurrentMediaTime()
            let fitImg = frame(scene, cache: cache, size: size, scale: fitScale, offset: CGPoint(x: -b.minX * fitScale, y: -b.minY * fitScale), dark: true)
            print("first frame fitted (\(Int(fitScale * 100))%): \(ms(t))")
            check(fitImg != nil, "fitted frame renders")
            if let out, let fitImg { writePNG(fitImg, to: out.appendingPathComponent("big-fit.png")) }
            // Pan at 100%: one cold frame, then 60 warm frames.
            var times: [Double] = []
            let start = scene.origins.values.first ?? .zero
            for i in 0..<61 {
                let o = CGPoint(x: -start.x + 100 - CGFloat(i) * 23, y: -start.y + 100 - CGFloat(i) * 11)
                let s = CACurrentMediaTime()
                let img = frame(scene, cache: cache, size: size, scale: 1, offset: o, dark: true)
                times.append((CACurrentMediaTime() - s) * 1000)
                if i == 0, let out, let img { writePNG(img, to: out.appendingPathComponent("big-100.png")) }
            }
            let warm = Array(times.dropFirst()).sorted()
            print(String(format: "pan at 100%%: cold %.1f ms, warm median %.1f ms, p95 %.1f ms (incl. bitmap readback)", times[0], warm[warm.count / 2], warm[Int(Double(warm.count) * 0.95)]))
            // Zoom sweep from 15% to 120%.
            var zt: [Double] = []
            for i in 0..<40 {
                let s = 0.15 * pow(8.0, Double(i) / 39)
                let sc = CGFloat(s)
                let c = scene.origins.values.first ?? .zero
                let st = CACurrentMediaTime()
                let img = frame(scene, cache: cache, size: size, scale: sc, offset: CGPoint(x: 700 - c.x * sc, y: 450 - c.y * sc), dark: true, zooming: true)
                zt.append((CACurrentMediaTime() - st) * 1000)
                if i == 5, let out, let img { writePNG(img, to: out.appendingPathComponent("big-low.png")) }
            }
            zt.sort()
            print(String(format: "zoom sweep 15%%-120%%: median %.1f ms, p95 %.1f ms, max %.1f ms", zt[zt.count / 2], zt[Int(Double(zt.count) * 0.95)], zt.last!))
            check(true, "frames drawn")
            _ = try? await conn.run("DROP DATABASE `\(db)`", askedBy: .person)
        } catch {
            _ = try? await conn.run("DROP DATABASE IF EXISTS `\(db)`", askedBy: .person)
            check(false, "500-table diagram", error.dataArmMessage)
        }
        await conn.close()
    }
}
