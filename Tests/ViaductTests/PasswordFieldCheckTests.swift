import XCTest
@testable import Viaduct

final class PasswordFieldCheckTests: XCTestCase {
    /// A secure field on a clock whose sleep moves time forward instantly.
    /// Each write puts the password in, unless the user's typing gets there
    /// first: the next `typedOver` writes end up with extra characters.
    final class FakeField {
        var value: String?
        var typedOver = 0
        var writes = 0
        var gone = false
        var current = Date(timeIntervalSince1970: 1_000_000)
        var sleeps: [TimeInterval] = []

        init(_ value: String?) {
            self.value = value
        }

        func write(_ password: String) {
            writes += 1
            guard !gone else { return }
            let bullets = String(repeating: "•", count: password.count)
            if typedOver > 0 {
                typedOver -= 1
                value = bullets + "••"
            } else {
                value = bullets
            }
        }
    }

    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func check(_ field: FakeField, password: String = "aaaa") -> PasswordFieldCheck {
        PasswordFieldCheck(password: password,
                           read: { field.gone ? nil : field.value },
                           write: { field.write(password) },
                           sleep: { seconds in
                               field.sleeps.append(seconds)
                               field.current = field.current.addingTimeInterval(seconds)
                           },
                           now: { field.current })
    }

    func testBulletPerCharacterHoldsThePassword() {
        XCTAssertTrue(PasswordFieldCheck.holdsPassword("••••", "aaaa"))
        XCTAssertFalse(PasswordFieldCheck.holdsPassword("•••••••", "aaaa"))
        XCTAssertFalse(PasswordFieldCheck.holdsPassword("•••", "aaaa"))
        XCTAssertFalse(PasswordFieldCheck.holdsPassword("", "aaaa"))
        XCTAssertFalse(PasswordFieldCheck.holdsPassword(nil, "aaaa"))
    }

    /// Whether the field shows one bullet per character, per UTF-16 unit or
    /// per scalar, a password outside ASCII still reads as held.
    func testNonASCIIPasswordHoldsAtAnyCount() {
        let password = "pä🇮🇱"
        XCTAssertTrue(PasswordFieldCheck.holdsPassword(String(repeating: "•", count: password.count), password))
        XCTAssertTrue(PasswordFieldCheck.holdsPassword(String(repeating: "•", count: password.utf16.count), password))
        XCTAssertTrue(PasswordFieldCheck.holdsPassword(
            String(repeating: "•", count: password.unicodeScalars.count), password))
    }

    func testUntouchedFieldIsLeftAlone() async throws {
        let field = FakeField("••••")

        let holds = try await check(field).ensure()

        XCTAssertTrue(holds)
        XCTAssertEqual(field.writes, 0)
        XCTAssertEqual(field.sleeps, [])
    }

    /// Typing got into the field after the fill: the password goes back in
    /// and the Return can follow straight away.
    func testTypedOverFieldIsWrittenAgain() async throws {
        let field = FakeField("•••••••••")

        let holds = try await check(field).ensure()

        XCTAssertTrue(holds)
        XCTAssertEqual(field.writes, 1)
        XCTAssertEqual(field.value, "••••")
        XCTAssertEqual(field.sleeps, [])
    }

    func testKeepsWritingWhileTypingGetsIn() async throws {
        let field = FakeField("••••••")
        field.typedOver = 2

        let holds = try await check(field).ensure()

        XCTAssertTrue(holds)
        XCTAssertEqual(field.writes, 3)
        XCTAssertEqual(field.value, "••••")
    }

    func testGivesUpAfterTwoSeconds() async throws {
        let field = FakeField("••••••")
        field.typedOver = .max

        let holds = try await check(field).ensure()

        XCTAssertFalse(holds)
        let waited = field.current.timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(waited, 2 - 1e-6)
        XCTAssertLessThan(waited, 2.05 + 1e-6)
        XCTAssertTrue(field.sleeps.allSatisfy { $0 == 0.05 })
    }

    func testFieldGoneGivesUp() async throws {
        let field = FakeField(nil)
        field.gone = true

        let holds = try await check(field).ensure()

        XCTAssertFalse(holds)
    }
}
