import Foundation

/// 网易云 weapi 协议公开使用的固定参数。
/// 这些参数属于客户端协议配置，不是用户凭证或服务端私钥。
enum NeteaseWeAPIConfiguration {
    static let nonce = "0CoJUm6Qyw8W8jud"
    static let secKey = "TA3YiYCfY2dDJQgg"
    static let aesIV = "0102030405060708"
    static let encSecKey = "84ca47bca10bad09a6b04c5c927ef077d9b9f1e37098aa3eac6ea70eb59df0aa28b691b7e75e4f1f9831754919ea784c8f74fbfadf2898b0be17849fd656060162857830e241aba44991601f137624094c114ea8d17bce815b0cd4e5b8e2fbaba978c6d1d14dc3d1faf852bdd28818031ccdaaa13a6018e1024e2aae98844210"
}
