// NeteaseAPIKeys.swift
// 网易云 weapi / eapi 加密所需的协议级常量。
// 这些值来自网易云 Web 客户端的公开 JS，属于协议参数而非用户凭证。
// 如需替换，只改此文件即可；未来可通过 .xcconfig 注入以避免明文提交。

enum NeteaseAPIKeys {
    // MARK: - weapi (NeteaseAPI)

    /// AES-CBC 第一轮加密密钥
    static let nonce     = "0CoJUm6Qyw8W8jud"
    /// AES-CBC 第二轮加密密钥
    static let secKey    = "TA3YiYCfY2dDJQgg"
    /// AES-CBC IV
    static let aesIV     = "0102030405060708"
    /// RSA 加密后的 secKey，随请求一起发送
    static let encSecKey = "84ca47bca10bad09a6b04c5c927ef077d9b9f1e37098aa3eac6ea70eb59df0aa28b691b7e75e4f1f9831754919ea784c8f74fbfadf2898b0be17849fd656060162857830e241aba44991601f137624094c114ea8d17bce815b0cd4e5b8e2fbaba978c6d1d14dc3d1faf852bdd28818031ccdaaa13a6018e1024e2aae98844210"

    // MARK: - eapi (NeteasePlayReporter)

    /// AES-ECB 加密密钥，用于播放行为上报
    static let eapiKey   = "e82ckenh8dichen8"
}
