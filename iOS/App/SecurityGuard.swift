import Foundation

/// Hard stops for payment, sign-in and identity screens. Decided on the phone,
/// not by the agent: a trip refuses every command, sends only a short code
/// (never a label from the screen) to the relay, and asks the owner in Mobile
/// Dive with the same Allow / Don't Allow card the built-in brains use
/// (`onAsk` → FlightLive). Only the owner's Allow clears it, and only for the
/// specific screen that tripped it: moving to another screen checks again.
///
/// Words are kept lowercased and matched on a folded label.
/// A false positive costs one tap on the phone; a missed payment screen costs
/// the owner money, so the list leans toward stopping.
struct SecurityGuard: Sendable {
    struct Verdict: Equatable, Sendable {
        enum Action: Equatable, Sendable { case clear, stop }
        let action: Action
        /// Machine code for the relay, e.g. "finance_app", "secure_field".
        let code: String
        /// Fixed words for the owner. Never taken from the screen.
        let why: String
        static let clear = Verdict(action: .clear, code: "", why: "")
        static func stop(_ code: String, _ why: String) -> Self { .init(action: .stop, code: code, why: why) }
    }

    /// Texts a command may not put into a field: an ID or a full card number.
    static let idPatterns: [(code: String, why: String, pattern: String)] = [
        ("resident_id", "주민등록번호로 보이는 숫자가 들어 있어 입력을 멈췄습니다.", #"(?<!\d)\d{6}\s?-?\s?\d{7}(?!\d)"#),
        ("card_number", "카드번호로 보이는 16자리 숫자가 들어 있어 입력을 멈췄습니다.", #"(?<!\d)(?:\d{4}[ -]?){3}\d{4}(?!\d)"#),
        ("driver_license", "운전면허번호로 보이는 숫자가 들어 있어 입력을 멈췄습니다.", #"(?<!\d)\d{2}-\d{2}-\d{6}-\d{2}(?!\d)"#),
    ]

    var secretWords = ["비밀번호", "간편비밀번호", "암호", "password", "passcode",
                       "인증번호", "인증 코드", "verification code", "verificationcode", "otp", "one-time code",
                       "cvc", "보안코드", "주민등록번호", "주민번호", "여권번호", "운전면허"]
    var paymentWords = ["결제", "결제하기", "결제수단", "카드번호", "카드 정보", "신용카드", "체크카드",
                        "계좌번호", "송금", "이체", "환전", "포인트 사용", "청구서", "납부",
                        "payment", "checkout", "pay now", "place order"]
    var authWords = ["face id", "touch id", "얼굴 인식", "지문", "생체 인증", "잠금 해제", "passcode"]
    var keypadHints = ["face id", "touch id", "지문", "암호", "passcode", "지우기", "delete"]
    /// Foreground apps (lowercased display names, as FlightLive reads them).
    /// Avoid overly short ASCII fragments like "pass" or "nh" that match unrelated apps (Compass, NHN).
    var financeApps = ["토스", "카카오뱅크", "카카오페이", "네이버페이", "페이코", "payco",
                       "신한", "국민은행", "kb국민", "kb스타", "하나은행", "우리은행",
                       "농협", "nh농협", "nh스마트", "nh올원", "기업은행", "ibk",
                       "케이뱅크", "토스뱅크", "저축은행", "증권", "페이북", "paybooc",
                       "신용카드", "현대카드", "삼성카드", "신한카드", "국민카드", "롯데카드", "우리카드", "하나카드", "비씨카드", "bc카드",
                       "삼성페이", "애플페이", "쿠페이", "패스", "pass by", "skt pass", "kt pass", "u+ pass",
                       "정부24", "홈택스", "국세청", "건강보험", "지갑", "wallet",
                       "캐시비", "티머니", "1password", "bitwarden"]
    /// Exact app display names (lowercased) that would cause false positives as substrings.
    var exactFinanceApps: Set<String> = ["pass", "nh"]

    /// Settings the owner can turn on so a picture or a tree carries no notifications.
    static let privacyAdvice: [String] = [
        "집중 모드를 켜세요(제어 센터 → 집중 모드 → 업무/방해금지). 알림 배너가 화면과 트리에 뜨지 않습니다.",
        "설정 → 알림 → 미리보기 표시를 끄세요. 배너가 떠도 내용이 가려집니다.",
        "세션은 30분이 지나거나 명령이 2분 동안 없으면 폰에서 스스로 끝납니다.",
    ]

    static func fold(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func hit(_ label: String, _ words: [String]) -> Bool {
        words.contains { label.contains($0) }
    }

    /// The screen in front, before anything is described or run.
    func inspect(app: String, names: ControlNames?) -> Verdict {
        let front = Self.fold(app)
        if exactFinanceApps.contains(front) || financeApps.contains(where: { front.contains($0) }) {
            return .stop("finance_app", "금융·결제 앱 화면이 열려 있어 원격 제어를 멈췄습니다.")
        }
        guard let names, names.ok else { return .clear }
        let items = names.items ?? []

        // A secure text field, when the native patch (XCUIElementTypeSecureTextField == 50) is in.
        if items.contains(where: { $0.secure == true }) {
            return .stop("secure_field", "가려진 입력란(비밀번호 등)이 있어 원격 제어를 멈췄습니다.")
        }
        let labels = items.map { Self.fold($0.label) }
        if labels.contains(where: { hit($0, secretWords) }) {
            return .stop("secret_word", "비밀번호·인증번호 입력 화면으로 보여 원격 제어를 멈췄습니다.")
        }
        if labels.contains(where: { hit($0, authWords) }) {
            return .stop("auth_screen", "잠금·생체 인증 화면으로 보여 원격 제어를 멈췄습니다.")
        }
        // A numeric passcode or card keypad: eight or more single digits, low on the screen.
        let digits = items.filter { $0.touched && $0.label.count == 1 && $0.label.first.map { $0.isNumber } == true }
        if digits.count >= 8, digits.map({ $0.top + $0.tall / 2 }).reduce(0.0, +) / Double(digits.count) > 0.45 {
            return .stop("keypad", "숫자 키패드(비밀번호·카드 입력)로 보여 원격 제어를 멈췄습니다.")
        }
        if labels.contains(where: { hit($0, keypadHints) }), digits.count >= 4 {
            return .stop("keypad", "숫자 키패드(비밀번호·카드 입력)로 보여 원격 제어를 멈췄습니다.")
        }
        if labels.contains(where: { hit($0, paymentWords) }) {
            return .stop("payment_word", "결제·송금 화면으로 보여 원격 제어를 멈췄습니다.")
        }
        return .clear
    }

    /// Text a `paste` or `type_text` tool would enter.
    func inspectText(_ text: String) -> Verdict {
        for rule in Self.idPatterns where text.range(of: rule.pattern, options: .regularExpression) != nil {
            return .stop(rule.code, rule.why)
        }
        return .clear
    }
}
