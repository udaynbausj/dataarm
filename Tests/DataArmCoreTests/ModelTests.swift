import Foundation
import Testing
@testable import DataArmCore

@Test func profileSurvivesJSONRoundTrip() throws {
    let profile = ConnectionProfile(
        name: "orders replica",
        group: "Shop",
        environment: .production,
        color: .red,
        host: "db.internal",
        user: "reader",
        database: "orders",
        tls: .required,
        ssh: SSHTunnelConfig(host: "jump.internal", user: "ec2-user", keyPath: "~/.ssh/jump.pem"),
        readOnly: true
    )
    let decoded = try JSONDecoder().decode(ConnectionProfile.self, from: JSONEncoder().encode(profile))
    #expect(decoded == profile)
}

@Test func primaryKeyComesFromThePrimaryIndex() {
    let structure = TableStructure(
        table: TableSummary(database: "d", name: "t", kind: .table),
        columns: [],
        indexes: [
            IndexDefinition(name: "idx_a", columns: ["a"], isUnique: false, isPrimary: false, type: "BTREE"),
            IndexDefinition(name: "PRIMARY", columns: ["order_id", "tag"], isUnique: true, isPrimary: true, type: "BTREE"),
        ],
        foreignKeys: [],
        createStatement: ""
    )
    #expect(structure.primaryKey == ["order_id", "tag"])
}
