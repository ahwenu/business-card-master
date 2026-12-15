import Foundation
import SaberaAppSDK

/// 前回接続したグラスの ID を保存し、次回起動時の自動接続に使う。
final class UserDefaultsDevicePersistence: SdkDevicePersistence {
    private let key = "com.ahwenu.saberanote.lastDeviceId"

    var lastDeviceId: String? {
        get { UserDefaults.standard.string(forKey: key) }
        set {
            if let value = newValue {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
}
