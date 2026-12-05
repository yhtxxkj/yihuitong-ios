/// 编译时注入：UAPI 密钥（真实值由 CI 从 GitHub Secrets 写入，仓库内仅为占位符）
enum KeyProvider {
    static let key = "uapi-PLACEHOLDER-SET-BY-CI"
}
