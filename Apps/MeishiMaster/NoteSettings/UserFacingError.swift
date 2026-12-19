import Foundation
import MapKit

/// 生の localizedDescription を、ユーザーに見せられる日本語に写像する
enum UserFacingError {
    static func describe(_ error: Error, fallback: String = "うまくいきませんでした。もう一度お試しください。") -> String {
        if let api = error as? APIError {
            let m = api.message
            if m.contains("401") || m.contains("403") || m.lowercased().contains("invalid api key") || m.lowercased().contains("unauthorized") {
                return "API キーが正しくないか、権限がありません。設定 › AI でキーを確認してください。"
            }
            if m.contains("429") || m.lowercased().contains("rate limit") || m.lowercased().contains("quota") {
                return "利用上限に達しています。しばらく待つか、プロバイダーの利用状況を確認してください。"
            }
            if m.contains("HTTP 5") { return "AI サービス側で問題が起きています。しばらくしてから再度お試しください。" }
            return m
        }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: return "インターネットに接続できません。通信環境を確認してください。"
            case .timedOut: return "通信がタイムアウトしました。もう一度お試しください。"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return "サーバーに接続できません。しばらくしてから再度お試しください。"
            case .cancelled: return "中断しました。"
            default: break
            }
        }
        if let mk = error as? MKError {
            switch mk.code {
            case .directionsNotFound: return "経路が見つかりませんでした。別の目的地を試してください。"
            case .placemarkNotFound: return "場所が見つかりませんでした。別の言葉で検索してください。"
            case .serverFailure, .loadingThrottled: return "地図サービスが混み合っています。しばらくしてから再度お試しください。"
            default: break
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return "通信エラーが発生しました。通信環境を確認してください。" }
        if ns.domain == "MKErrorDomain" { return "地図の情報を取得できませんでした。" }
        if ns.domain.hasPrefix("kCLError") || ns.domain == "kCLErrorDomain" { return "現在地を取得できませんでした。" }
        let text = error.localizedDescription
        // 英語の定型文はそのまま出さない
        if text.hasPrefix("The operation couldn") || text.hasPrefix("The operation could not") { return fallback }
        return text
    }
}
