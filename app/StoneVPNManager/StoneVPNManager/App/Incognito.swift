import AppKit
import Observation
import StoneVPNCore

/// Режим інкогніто: показати застосунок комусь, не світячи реальні домени та IP.
/// Вмикається/вимикається кліком по іконці в menubar з затиснутим Option. Лише на час роботи
/// застосунку (не зберігається): після перезапуску все знову справжнє — і це видно.
/// Маскує тільки відображення: дії, налаштування й файли працюють зі справжніми значеннями.
@Observable @MainActor
final class Incognito {
    static let shared = Incognito()

    private(set) var on = false
    /// Підміни живуть увесь сеанс: повторне ввімкнення показує ті самі «фейкові» адреси.
    @ObservationIgnored private let redactor = Redactor()

    func toggle() { on.toggle() }
    func setOn(_ v: Bool) { on = v }

    /// Чи відкрили поповер кліком з Option (MenuBarExtra не віддає сам клік — читаємо модифікатори).
    static var optionHeld: Bool { NSEvent.modifierFlags.contains(.option) }

    func mask(_ s: String) -> String { on ? redactor.mask(s) : s }
}

/// Текст для екрана: в інкогніто — з підміненими адресами. Читання `on` у `body` підписує view на зміни.
@MainActor func redact(_ s: String) -> String { Incognito.shared.mask(s) }
@MainActor func redact(_ s: String?) -> String? { s.map(Incognito.shared.mask) }
@MainActor var incognito: Bool { Incognito.shared.on }

extension AppModel {
    /// Назва профілю для екрана (alias / title / name; у Cisco name — це хост).
    func shown(_ p: Profile) -> String { redact(prefs.display(p)) }
}
