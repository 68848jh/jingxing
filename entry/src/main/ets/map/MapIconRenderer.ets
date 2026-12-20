import {
  CameraClass,
  cameraClassOf,
  MapMarkerData,
  MarkerKind
} from '../models/MapDataSource'
import { VerifyStatus } from '../models/RoadModel'
import {
  CANVAS_ACCENT_LIGHT,
  CANVAS_STATUS_SUCCESS,
  CANVAS_STATUS_WARNING,
  COLOR_CAMERA_INNER_PERMIT,
  COLOR_CAMERA_OUTER_PERMIT,
  COLOR_CAMERA_PEAK_HOURS,
  COLOR_CAMERA_STOPPED
} from '../utils/AppTheme'

export enum IconGlyph {
  NONE,
  CAMERA,
  PIN
}

export interface RgbColor {
  r: number
  g: number
  b: number
}

export const DEFAULT_DENSITY: number = 3.0
export const BASE_DPI: number = 160
export const MIN_ICON_PX: number = 24
export const MAX_ICON_PX: number = 192

export function glyphShortKey(glyph: IconGlyph): string {
  if (glyph === IconGlyph.CAMERA) {
    return 'cam'
  }
  if (glyph === IconGlyph.PIN) {
    return 'pin'
  }
  return 'dot'
}

/** 点位图标样式桶唯一键（颜色#图形），用于图标缓存与 MassPointOverlay 分层复用 */
export function markerStyleKey(color: string, glyph: IconGlyph, recent: boolean = false): string {
  return color + '#' + glyphShortKey(glyph) + (recent ? '#new' : '')
}

export function markerStyleKeyOf(data: MapMarkerData): string {
  return markerStyleKey(markerIconColor(data), markerIconGlyph(data))
}

/**
 * 常驻海量点图层的创建顺序（从底到顶）：
 * 灰（停拍/待确认）在最底层，红（六环内进京证）在最顶层，确保中低缩放密集处重点执法点不被灰点盖住。
 */
export const ORDERED_STYLE_KEYS: Array<string> = [
  COLOR_CAMERA_STOPPED + '#cam',
  COLOR_CAMERA_STOPPED + '#cam#new',
  COLOR_CAMERA_OUTER_PERMIT + '#pin',
  COLOR_CAMERA_OUTER_PERMIT + '#cam',
  COLOR_CAMERA_OUTER_PERMIT + '#cam#new',
  COLOR_CAMERA_PEAK_HOURS + '#cam',
  COLOR_CAMERA_PEAK_HOURS + '#cam#new',
  COLOR_CAMERA_INNER_PERMIT + '#cam',
  COLOR_CAMERA_INNER_PERMIT + '#cam#new'
]

export function markerIconColor(data: MapMarkerData): string {
  if (data.kind === MarkerKind.CUSTOM) {
    return CANVAS_ACCENT_LIGHT
  }
  switch (cameraClassOf(data)) {
    case CameraClass.A_INNER_PERMIT:
      return COLOR_CAMERA_INNER_PERMIT
    case CameraClass.B_PEAK_HOURS:
      return COLOR_CAMERA_PEAK_HOURS
    case CameraClass.C_STOPPED_OR_CASE:
      return COLOR_CAMERA_STOPPED
    case CameraClass.D_OUTER_PERMIT_REGION:
      return COLOR_CAMERA_OUTER_PERMIT
    default:
      return data.verifyStatus === VerifyStatus.VERIFIED ? CANVAS_STATUS_SUCCESS : CANVAS_STATUS_WARNING
  }
}

export function markerIconGlyph(data: MapMarkerData): IconGlyph {
  if (data.kind === MarkerKind.REGION_HINT) {
    return IconGlyph.PIN
  }
  if (data.kind === MarkerKind.CAMERA) {
    return IconGlyph.CAMERA
  }
  return IconGlyph.NONE
}

export function parseHexColor(hex: string): RgbColor {
  let s: string = hex.trim()
  if (s.startsWith('#')) {
    s = s.substring(1)
  }
  if (s.length === 8) {
    s = s.substring(2)
  }
  if (s.length !== 6) {
    return { r: 136, g: 136, b: 136 }
  }
  const value: number = parseInt(s, 16)
  if (isNaN(value)) {
    return { r: 136, g: 136, b: 136 }
  }
  return {
    r: (value >> 16) & 0xFF,
    g: (value >> 8) & 0xFF,
    b: value & 0xFF
  }
}

export function inCameraGlyph(u: number, v: number): boolean {
  const inBody: boolean = u >= 0.24 && u <= 0.76 && v >= 0.44 && v <= 0.76
  const halfW: number = 0.11 + (0.44 - v) * 0.55
  const inBump: boolean = v >= 0.33 && v <= 0.44 && Math.abs(u - 0.5) <= halfW
  const lensDx: number = u - 0.5
  const lensDy: number = v - 0.6
  const inLens: boolean = lensDx * lensDx + lensDy * lensDy < 0.085 * 0.085
  return (inBody || inBump) && !inLens
}

export function inPinGlyph(u: number, v: number): boolean {
  const dx: number = u - 0.5
  const headDy: number = v - 0.4
  const inHead: boolean = dx * dx + headDy * headDy <= 0.17 * 0.17
  const tailHalf: number = 0.17 * (1 - (v - 0.52) / 0.3)
  const inTail: boolean = v >= 0.52 && v <= 0.82 && Math.abs(dx) <= tailHalf
  const inHole: boolean = dx * dx + headDy * headDy < 0.075 * 0.075
  return (inHead || inTail) && !inHole
}

export function glyphCoverage(x: number, y: number, size: number, glyph: IconGlyph): number {
  if (glyph === IconGlyph.NONE) {
    return 0
  }
  let hit: number = 0
  for (let sy = 0; sy < 3; sy++) {
    for (let sx = 0; sx < 3; sx++) {
      const u: number = (x + (sx + 0.5) / 3) / size
      const v: number = (y + (sy + 0.5) / 3) / size
      const inside: boolean = glyph === IconGlyph.CAMERA ? inCameraGlyph(u, v) : inPinGlyph(u, v)
      if (inside) {
        hit += 1
      }
    }
  }
  return hit / 9
}

export function buildIconPixels(size: number, core: RgbColor, glyph: IconGlyph): ArrayBuffer {
  const buf: ArrayBuffer = new ArrayBuffer(size * size * 4)
  const px: Uint8Array = new Uint8Array(buf)
  const center: number = (size - 1) / 2
  const outerR: number = size / 2
  const ringR: number = Math.max(1, outerR * (2 / (20 / 2)))
  const innerR: number = Math.max(0.5, outerR - ringR)
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const dx: number = x - center
      const dy: number = y - center
      const dist: number = Math.sqrt(dx * dx + dy * dy)
      const offset: number = (y * size + x) * 4
      if (dist > outerR + 0.5) {
        px[offset] = 0
        px[offset + 1] = 0
        px[offset + 2] = 0
        px[offset + 3] = 0
        continue
      }
      const dotAlpha: number = clamp01(outerR - dist + 0.5)
      const fillAlpha: number = clamp01(innerR - dist + 0.5)
      const glyphAlpha: number = fillAlpha > 0 ? glyphCoverage(x, y, size, glyph) * fillAlpha : 0
      let r: number = 255
      let g: number = 255
      let b: number = 255
      r = Math.round(r + (core.r - r) * fillAlpha)
      g = Math.round(g + (core.g - g) * fillAlpha)
      b = Math.round(b + (core.b - b) * fillAlpha)
      r = Math.round(r + (255 - r) * glyphAlpha)
      g = Math.round(g + (255 - g) * glyphAlpha)
      b = Math.round(b + (255 - b) * glyphAlpha)
      px[offset] = r
      px[offset + 1] = g
      px[offset + 2] = b
      px[offset + 3] = Math.round(dotAlpha * 255)
    }
  }
  return buf
}

export function clamp01(v: number): number {
  if (v < 0) {
    return 0
  }
  if (v > 1) {
    return 1
  }
  return v
}

/** 对称留白，原圆心始终对应 MassPointOverlay 的 0.5/0.5 锚点。 */
export function recentIconSize(size: number): number {
  return size + 2 * Math.ceil(size * 0.3)
}

// 固定字形避免逐点 UI / Canvas / 字体加载；所有新增点复用同一类静态 PixelMap。
const NEW_GLYPH: string[] = [
  '000000000000000000000000', '000000000000000000000000',
  '000000100000000000000000', '000000110000000000001100',
  '000000110000000001111100', '000000110000011111110000',
  '001111111111011000000000', '000000000000011000000000',
  '000110000110011000000000', '000011001100011000000000',
  '011111111111111000000000', '000000000000011111111110',
  '000000110000011111111100', '000000110000011000110000',
  '001111111111011000110000', '000000110000011000110000',
  '000110110100011000110000', '001110110110011000110000',
  '001100110010110000110000', '001000110000110000110000',
  '000000110000100000110000', '000111110001100000110000',
  '000011000001000000110000', '000000000000000000000000'
]

export function buildRecentIconPixels(size: number, core: RgbColor, glyph: IconGlyph): ArrayBuffer {
  const output: number = recentIconSize(size)
  const pad: number = (output - size) / 2
  const px: Uint8Array = new Uint8Array(output * output * 4)
  const base: Uint8Array = new Uint8Array(buildIconPixels(size, core, glyph))
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const src: number = (y * size + x) * 4
      const dst: number = ((y + pad) * output + x + pad) * 4
      for (let c = 0; c < 4; c++) {
        px[dst + c] = base[src + c]
      }
    }
  }
  const cx: number = (output - 1) / 2 + size * 0.4
  const cy: number = (output - 1) / 2 - size * 0.4
  const radius: number = size * 0.3
  const textSize: number = radius * 1.45
  for (let y = 0; y < output; y++) {
    for (let x = 0; x < output; x++) {
      const dist: number = Math.sqrt((x - cx) * (x - cx) + (y - cy) * (y - cy))
      if (dist > radius) {
        continue
      }
      const gx: number = Math.floor((x - cx + textSize / 2) / textSize * 24)
      const gy: number = Math.floor((y - cy + textSize / 2) / textSize * 24)
      const white: boolean = dist > radius - Math.max(1, size * 0.045)
        || (gx >= 0 && gx < 24 && gy >= 0 && gy < 24 && NEW_GLYPH[gy].charAt(gx) === '1')
      const dst: number = (y * output + x) * 4
      px[dst] = white ? 255 : 8
      px[dst + 1] = white ? 255 : 127
      px[dst + 2] = white ? 255 : 140
      px[dst + 3] = 255
    }
  }
  return px.buffer
}

export function buildStackIconPixels(size: number, backCore: RgbColor, frontCore: RgbColor): ArrayBuffer {
  const buf: ArrayBuffer = new ArrayBuffer(size * size * 4)
  const px: Uint8Array = new Uint8Array(buf)
  const center: number = (size - 1) / 2
  const outerR: number = size / 2
  const r: number = outerR * 0.72
  const ringW: number = Math.max(1, r * (2 / (20 / 2)))
  const shift: number = outerR * 0.22
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const dx: number = x - center
      const dy: number = y - center
      const offset: number = (y * size + x) * 4
      const bdx: number = dx + shift
      const bdy: number = dy + shift
      const bd: number = Math.sqrt(bdx * bdx + bdy * bdy)
      const bDot: number = clamp01(r - bd + 0.5)
      const bFill: number = clamp01(r - ringW - bd + 0.5)
      const fdx: number = dx - shift
      const fdy: number = dy - shift
      const fd: number = Math.sqrt(fdx * fdx + fdy * fdy)
      const fDot: number = clamp01(r - fd + 0.5)
      const fFill: number = clamp01(r - ringW - fd + 0.5)
      if (bDot <= 0 && fDot <= 0) {
        continue
      }
      const br: number = 255 + (backCore.r - 255) * bFill
      const bg: number = 255 + (backCore.g - 255) * bFill
      const bb: number = 255 + (backCore.b - 255) * bFill
      const fr: number = 255 + (frontCore.r - 255) * fFill
      const fg: number = 255 + (frontCore.g - 255) * fFill
      const fb: number = 255 + (frontCore.b - 255) * fFill
      const outA: number = fDot + bDot * (1 - fDot)
      if (outA <= 0) {
        continue
      }
      px[offset] = Math.round((br * bDot * (1 - fDot) + fr * fDot) / outA)
      px[offset + 1] = Math.round((bg * bDot * (1 - fDot) + fg * fDot) / outA)
      px[offset + 2] = Math.round((bb * bDot * (1 - fDot) + fb * fDot) / outA)
      px[offset + 3] = Math.round(outA * 255)
    }
  }
  return buf
}
