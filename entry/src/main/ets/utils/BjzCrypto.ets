/**
 * 京行 - 进京证登录加密
 *
 * 官方登录页的密码不是明文提交的，前端做了两件事，这里必须一模一样地复刻：
 *   1) 密码先取 32 位小写 md5；
 *   2) 把 {userIdentity, encryptedPwd, resetFlag} 这个 JSON 用 RSA 公钥加密，
 *      1024 位密钥按 117 字节（keySize/8 - 11）分段，每段单独加密再各自 base64 拼接。
 *
 * 【为什么必须分段】RSA PKCS#1 v1.5 单块最多 keySize/8 - 11 字节，
 * 超长直接报错；而官方前端的 `encryptUnicodeLong` 就是分段实现，
 * 服务端按同样的方式逐段解密，少一段就解不出来。
 *
 * 【明文为什么一定小于 117 字节】手机号 11 位 + md5 32 位 + 固定字段，
 * 总长稳定在 80 字节上下，正常只会有一段；这里仍按通用分段写，
 * 免得将来字段变长时出现"只加密了前半段"这种极难发现的错。
 */

import { util } from '@kit.ArkTS'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { makeLogger } from './AppLog'

const log = makeLogger('BjzCrypto')

/** RSA 1024 位单段可加密的最大字节数：128 - 11 */
const RSA_CHUNK_SIZE: number = 117

/** RSA 密钥规格 */
const RSA_KEY_SPEC: string = 'RSA1024'

/** RSA 填充方式（官方前端用 PKCS#1 v1.5） */
const RSA_TRANSFORMATION: string = 'RSA1024|PKCS1'

/** 字符串 → UTF-8 字节 */
export function utf8ToBytes(text: string): Uint8Array {
  const encoder: util.TextEncoder = new util.TextEncoder()
  return encoder.encodeInto(text)
}

/** 字节 → base64 */
export function bytesToBase64(bytes: Uint8Array): string {
  const helper: util.Base64Helper = new util.Base64Helper()
  return helper.encodeToStringSync(bytes)
}

/** base64 → 字节 */
export function base64ToBytes(text: string): Uint8Array {
  const helper: util.Base64Helper = new util.Base64Helper()
  return helper.decodeSync(text)
}

/** 字节 → 小写 hex */
function bytesToHex(bytes: Uint8Array): string {
  let out: string = ''
  for (let i = 0; i < bytes.length; i++) {
    const v: number = bytes[i]
    out += v < 16 ? '0' + v.toString(16) : v.toString(16)
  }
  return out
}

/**
 * 32 位小写 md5。
 * 与官方前端 `P.a` 一致：只对 UTF-8 字节做摘要，不做任何盐。
 */
export async function md5Hex(text: string): Promise<string> {
  const md: cryptoFramework.Md = cryptoFramework.createMd('MD5')
  await md.update({ data: utf8ToBytes(text) })
  const digest: cryptoFramework.DataBlob = await md.digest()
  return bytesToHex(digest.data)
}

/**
 * 用 base64 的 DER 公钥做"长文本"RSA 加密。
 *
 * @param plain 明文
 * @param pubKeyBase64 官方下发的公钥（DER X.509 SPKI，base64）
 * @returns 各段密文 base64 直接拼接的结果
 */
export async function rsaEncryptLong(plain: string, pubKeyBase64: string): Promise<string> {
  const der: Uint8Array = base64ToBytes(pubKeyBase64)
  const generator: cryptoFramework.AsyKeyGenerator =
    cryptoFramework.createAsyKeyGenerator(RSA_KEY_SPEC)
  const keyPair: cryptoFramework.KeyPair = await generator.convertKey({ data: der }, null)
  const plainBytes: Uint8Array = utf8ToBytes(plain)

  let result: string = ''
  let offset: number = 0
  while (offset < plainBytes.length) {
    const end: number = Math.min(offset + RSA_CHUNK_SIZE, plainBytes.length)
    const chunk: Uint8Array = plainBytes.slice(offset, end)
    // RSA 单块加密：每段都要重新 init，复用同一个 Cipher 会报状态错
    const cipher: cryptoFramework.Cipher = cryptoFramework.createCipher(RSA_TRANSFORMATION)
    await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, keyPair.pubKey, null)
    const encrypted: cryptoFramework.DataBlob = await cipher.doFinal({ data: chunk })
    result += bytesToBase64(encrypted.data)
    offset = end
  }
  return result
}

/**
 * 构造并加密登录明文。
 *
 * 字段名与顺序必须与官方前端一致：`userIdentity` 是手机号，`encryptedPwd` 是 md5，
 * `resetFlag` 固定 false。
 */
export async function buildEncryptData(mobile: string, password: string,
  pubKeyBase64: string): Promise<string> {
  const pwdMd5: string = await md5Hex(password)
  const plain: string = `{"userIdentity":"${mobile}","encryptedPwd":"${pwdMd5}","resetFlag":false}`
  const encrypted: string = await rsaEncryptLong(plain, pubKeyBase64)
  log.i('encrypt done, plainLen=' + String(plain.length) + ' outLen=' + String(encrypted.length))
  return encrypted
}

/**
 * 构造并加密短信验证码登录明文。
 *
 * 与密码登录的区别：明文只有 `{mobile, smsCode}` 两个字段，没有密码、没有 resetFlag；
 * 长度远小于 117 字节，实际只会有一段，这里仍走通用分段函数保证实现统一。
 */
export async function buildSmsEncryptData(mobile: string, smsCode: string,
  pubKeyBase64: string): Promise<string> {
  const plain: string = `{"mobile":"${mobile}","smsCode":"${smsCode}"}`
  const encrypted: string = await rsaEncryptLong(plain, pubKeyBase64)
  log.i('sms encrypt done, outLen=' + String(encrypted.length))
  return encrypted
}
