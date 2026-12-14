/**
 * 京行 - 进京证 HTTP 薄封装
 *
 * 【为什么单独一层】进京证链路有三类请求（认证域表单、交管域 JSON、SSO 回调），
 * 头和超时规则各不相同，但"失败一律折成结果对象、不抛异常"这条必须一致：
 * 上层要做的是"决定降级还是重试"，不是接异常。
 *
 * 【不设 maxRedirects】鸿蒙 http 里 `maxRedirects: 0` 不是"返回 302"，
 * 而是直接抛 2300047；跳转头只能从 `on('headersReceive')` 捞。
 * 业务接口用默认跟随即可，登录跳转那条链交给 WebView。
 */

import { http } from '@kit.NetworkKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { makeLogger } from '../utils/AppLog'
import {
  BJZ_CONNECT_TIMEOUT_MS,
  BJZ_READ_TIMEOUT_MS,
  BJZ_SOURCE
} from '../config/BjzConfig'

const log = makeLogger('BjzHttp')

/** 一次请求的结果（永不抛异常） */
export interface BjzHttpResult {
  /** 仅在调用网络层之前主动中止时标记为 false。 */
  sent?: boolean
  /** 网络层是否成功（HTTP 2xx） */
  ok: boolean
  /** HTTP 状态码，网络异常时为 0 */
  status: number
  /** 响应体文本，可能为空串 */
  body: string
  /** 是否判定为登录失效（401） */
  unauthorized: boolean
  /** 网络层错误描述 */
  error: string
}

function emptyResult(error: string): BjzHttpResult {
  return { ok: false, status: 0, body: '', unauthorized: false, error: error }
}

interface BusinessStatus {
  code?: number
}

function isUnauthorized(status: number, body: string): boolean {
  if (status === 401) {
    return true
  }
  try {
    const parsed = JSON.parse(body) as BusinessStatus
    return !!parsed && parsed.code === 401
  } catch (err) {
    return false
  }
}

/**
 * POST JSON 到交管域。
 *
 * @param url 完整地址
 * @param jsonBody 已序列化的 JSON 文本
 * @param token jjzToken；空串表示不带 Authorization
 * @param referer Referer 头；换 token 那条接口必须带，否则被拒
 */
export async function bjzPostJson(url: string, jsonBody: string, token: string,
  referer: string = ''): Promise<BjzHttpResult> {
  const request: http.HttpRequest = http.createHttp()
  try {
    const headers: Record<string, string> = {
      'Content-Type': 'application/json;charset=utf-8',
      'source': BJZ_SOURCE,
      'X-Requested-With': 'XMLHttpRequest'
    }
    if (token !== '') {
      headers['Authorization'] = token
    }
    if (referer !== '') {
      headers['Referer'] = referer
    }
    const resp: http.HttpResponse = await request.request(url, {
      method: http.RequestMethod.POST,
      header: headers,
      extraData: jsonBody,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: BJZ_CONNECT_TIMEOUT_MS,
      readTimeout: BJZ_READ_TIMEOUT_MS,
      usingCache: false
    })
    const body: string = typeof resp.result === 'string' ? resp.result : ''
    const status: number = resp.responseCode
    return {
      ok: status >= 200 && status < 300,
      status: status,
      body: body,
      unauthorized: isUnauthorized(status, body),
      error: ''
    }
  } catch (err) {
    const e: BusinessError = err as BusinessError
    log.w('post failed: ' + String(e.code))
    return emptyResult('网络请求失败（' + String(e.code) + '）')
  } finally {
    request.destroy()
  }
}

/**
 * GET 交管域（带 token）。
 */
export async function bjzGetJson(url: string, token: string): Promise<BjzHttpResult> {
  const request: http.HttpRequest = http.createHttp()
  try {
    const headers: Record<string, string> = {
      'source': BJZ_SOURCE,
      'X-Requested-With': 'XMLHttpRequest'
    }
    if (token !== '') {
      headers['Authorization'] = token
    }
    const resp: http.HttpResponse = await request.request(url, {
      method: http.RequestMethod.GET,
      header: headers,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: BJZ_CONNECT_TIMEOUT_MS,
      readTimeout: BJZ_READ_TIMEOUT_MS,
      usingCache: false
    })
    const body: string = typeof resp.result === 'string' ? resp.result : ''
    const status: number = resp.responseCode
    return {
      ok: status >= 200 && status < 300,
      status: status,
      body: body,
      unauthorized: isUnauthorized(status, body),
      error: ''
    }
  } catch (err) {
    const e: BusinessError = err as BusinessError
    log.w('get failed: ' + String(e.code))
    return emptyResult('网络请求失败（' + String(e.code) + '）')
  } finally {
    request.destroy()
  }
}
