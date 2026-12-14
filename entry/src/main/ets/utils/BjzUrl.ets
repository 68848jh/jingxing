/**
 * 京行 - 从回调地址里取 SSO token
 *
 * 【为什么不限定域名】登录成功后落点可能在认证域、portal 域、交管域任一个，
 * 限定域名等于赌，赌错的表现是"登录超时"——最难查的一类问题。
 * 这里只按"键名含 token + 值长度够"过滤。
 *
 * 【为什么要看 hash】官方 SPA 有些跳转把参数放在 # 后面，
 * 只看 ? 会漏掉一半。
 */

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
    if (key.indexOf('token') < 0) {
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
  if (url === '') {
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

/**
 * 是否是登录相关的地址。
 * 只用来决定"要不要看一眼这个 URL"，不参与鉴权判断。
 */
export function isBjzLoginUrl(url: string): boolean {
  return url.indexOf('bjt.beijing.gov.cn') >= 0
    || url.indexOf('jtgl.beijing.gov.cn') >= 0
    || url.indexOf('beijing.gov.cn') >= 0
}
