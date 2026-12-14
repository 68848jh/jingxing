/** 仅接受配置中的北京通和交管 HTTPS 回调。 */
import { BJZ_AUTH_BASE, BJZ_PORTAL_BASE, BJZ_SSP_BASE, BJZ_JJZ_BASE, BJZ_JJZ_API_BASE } from '../config/BjzConfig'

/** token 最短长度：正常 token 都远超这个值，用它过滤掉 state=100009 这类短值 */
const TOKEN_MIN_LENGTH: number = 20

function scanPairs(segment: string): string {
  if (segment === '') {
    return ''
  }
  const pairs: Array<string> = segment.split('&')
  for (let i = 0; i < pairs.length; i++) {
    const pair: string = pairs[i]
    const eq: number = pair.indexOf('=')
    if (eq <= 0) {
      continue
    }
    const key: string = pair.substring(0, eq).toLowerCase()
    if (key !== 'token' && key !== 'ssotoken' && key !== 'access_token') {
      continue
    }
    let value: string = pair.substring(eq + 1)
    try {
      value = decodeURIComponent(value)
    } catch (e) {
      // 解码失败就用原值，不影响长度判断
    }
    if (value.length >= TOKEN_MIN_LENGTH) {
      return value
    }
  }
  return ''
}

/**
 * 从 URL 里提取 SSO token；取不到返回空串。
 */
export function extractSsoToken(url: string): string {
  if (!isBjzLoginUrl(url)) {
    return ''
  }
  const hashIndex: number = url.indexOf('#')
  const queryIndex: number = url.indexOf('?')
  // 先看 query（截到 # 之前），再看 hash
  if (queryIndex >= 0) {
    const end: number = hashIndex > queryIndex ? hashIndex : url.length
    const fromQuery: string = scanPairs(url.substring(queryIndex + 1, end))
    if (fromQuery !== '') {
      return fromQuery
    }
  }
  if (hashIndex >= 0) {
    return scanPairs(url.substring(hashIndex + 1))
  }
  return ''
}

export function isBjzLoginUrl(url: string): boolean {
  const origins: string[] = [BJZ_AUTH_BASE, BJZ_PORTAL_BASE, BJZ_SSP_BASE, BJZ_JJZ_BASE, BJZ_JJZ_API_BASE]
  return origins.some((origin: string): boolean => url.startsWith(origin + '/'))
}
