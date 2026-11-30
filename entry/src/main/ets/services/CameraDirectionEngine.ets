/**
 * 京行 - 摄像头拍向引擎
 *
 * 【职责】只做一件事：定义"什么算会被拍到"。拍向文字 → 方向向量；
 * 可拍区域 = 扇形（半径 CAPTURE_REACH_M、半角 35°）：单向是 1 个扇形，
 * "南北双向"/"东西双向" 是 2 个反向扇形，命中任一个即算；
 * 只有"双向"未指明轴向、或拍向缺失时才退回整圆。
 * 再加"行进方向与拍向夹角 < 60°"这一关。不碰坐标投影——那是评估引擎与几何模块的事。
 * 统一入口 isCaptured，评估、红圈、清单三处只走它。
 *
 * 【为什么单独成模块】拍向规则（双向怎么写、锥角多少度、解析不出怎么办）
 * 此前在 RouteService 与 RouteEvaluationEngine 各写一份，改口径要动两处，
 * 已出现过锥角漂移。以后所有"会不会拍到"的判定只走这里，改一处即可。
 */

/** 抓拍镜头的"正对锥角"半角（度）：行进方向与拍向夹角小于它才算迎面驶入镜头 */
const FACING_CONE_DEG: number = 60
/**
 * 中心线口径（米）：**唯一判定口径**，评估 / 红圈 / 清单 / 徽标全部走它。
 *
 * 【18 → 12】18 米在实际路网上证明太宽，理由不是"感觉严"，是几何：
 * 实测回龙观育知东路与回南北路交口，路线中心线离设备 4 米，
 * 而**这条路的车行道覆盖范围就有 ±22 米**——18 米的圈把整条路的每条车道都罩住了。
 * 于是"绕开它"只能在几何上整条街绕出去，而绕出去又撞下一台（4757，相距 1.4km），
 * 该区域 1.5km 内 27 台设备、四个方向基本均衡，结果是"永远规避失败"。
 *
 * 12 米的依据：设备立在路边（路缘 / 人行道边缘），路线走同一条路时，
 * 中心线到设备的横向距离通常就是 6~12 米（含路边停车带）。
 * 12 米能覆盖"同一条车道上真可能被拍"，又能把"隔一条车道 / 对向车道"排除。
 *
 * 【口径必须只在这里定义】历史上清单与判定各用一套数字，结果"卡片 3 个 / 红圈 0 个"。
 * 任何新代码需要这个数字，一律调 captureReachM()，不要自己写常数。
 */
const CAPTURE_REACH_M: number = 12
/**
 * 压线阈值（米）：车到镜头近到这个距离以内时，方位由定位噪声决定，
 * 不再判"在镜头前方还是后方"，一律按可拍算。
 *
 * 【必须是半径的比例，不能写死米数】这里曾经写死 15 米，而半径后来从 40/18 收到 12，
 * 于是 `offsetM <= 15` 对任何进入半径的点都恒真——**35° 视野角的扇形判定成了死代码**，
 * 只剩"距离 + 行进夹角"两关，镜头侧方与后方的车全被误判成命中。
 * 取半径的 40%（≈5 米）：5 米内确实是定位噪声主导，5~12 米之间方位可信，扇形照常生效。
 */
const FACING_VIEW_MIN_OFFSET_M: number = CAPTURE_REACH_M * 0.4
/** 单向镜头的视野半角（度）：车相对镜头的方位偏离拍向超过它就拍不到 */
const SECTOR_HALF_ANGLE_DEG: number = 35
const SECTOR_HALF_ANGLE_RAD: number = SECTOR_HALF_ANGLE_DEG * Math.PI / 180

export class CameraDirectionEngine {
  /** 拍向文字 → 起点方位（"南向北" → "南"） */
  static splitFrom(direction: string): string {
    const seg: Array<string> = direction.split('向')
    return seg.length === 2 ? seg[0] : ''
  }

  /** 拍向文字 → 目标方位（"南向北" → "北"） */
  static splitTo(direction: string): string {
    const seg: Array<string> = direction.split('向')
    return seg.length === 2 ? seg[1] : ''
  }

  /**
   * 拍向文字 → 单位向量 [east, north]。
   * 方向 = 目标方位 − 起点方位（"南向北" → 指向北 (0,+1)）。
   * 解析不出（无"向"分隔、非方位字、起点等于目标）返回空数组，
   * 调用方按"无方位信息"保守处理。
   */
  static parseCaptureVector(direction: string): Array<number> {
    const seg: Array<string> = direction.split('向')
    if (seg.length !== 2) {
      return []
    }
    const a: Array<number> = CameraDirectionEngine.tokenVector(seg[0])
    const b: Array<number> = CameraDirectionEngine.tokenVector(seg[1])
    if (a.length !== 2 || b.length !== 2) {
      return []
    }
    const e: number = b[0] - a[0]
    const n: number = b[1] - a[1]
    const len: number = Math.sqrt(e * e + n * n)
    if (len <= 0) {
      return []
    }
    return [e / len, n / len]
  }

  /**
   * 可拍区域是否为扇形（单向 1 个 / 双向 2 个）。
   * false 只有两种情况：拍向缺失，或"双向"未指明轴向——那时退回整圆，只看距离。
   */
  static hasCaptureSector(direction: string | undefined): boolean {
    return CameraDirectionEngine.parseCaptureVectors(direction).length > 0
  }

  /**
   * 是否"明确的单向"拍向（只有 1 个扇形）。
   *
   * 与 hasCaptureSector 的区别：那个只问"有没有扇形"，双向也算有；
   * 这里问的是"是不是单一方向"，双向（2 个反向扇形）与轴向不明/缺失（整圆）
   * 都返回 false。
   *
   * 【为什么需要这个区分】主辅路的几何截断阈值 CARRIAGEWAY_SIDE_WIDTH_M（10.8m）
   * 是从"单向扇形 18×sin35°≈10.3m"的横向上限推出来的。双向是 2 个反向扇形、
   * 无向是 18m 整圆，可拍横向半径本来就是 18m——在 11~17m 处照样拍得到。
   * 对这两类套 10.8m 截断会把真实命中漏报成"不拍"。
   */
  static isDirectional(direction: string | undefined): boolean {
    return CameraDirectionEngine.parseCaptureVectors(direction).length === 1
  }

  /**
   * 拍向文字 → 一组单位向量。
   *
   * - 单向 "南向北"      → 1 个向量（指向北）
   * - "南北双向"        → 2 个反向向量（北 + 南）
   * - "东西双向"        → 2 个反向向量（东 + 西）
   * - "双向" / "均能拍到" → 空数组（轴向不明，退回整圆）
   * - 解析不出          → 空数组
   *
   * 【为什么双向不能按整圆】"南北双向"是镜头朝南北各拍一次，东西向行驶的车
   * 只是从镜头侧面掠过，拍不到。按整圆判定会把它也算命中（6337 条里 599 条是双向类），
   * 这是"为了不存在风险绕路"的一大来源。
   */
  static parseCaptureVectors(direction: string | undefined): Array<Array<number>> {
    if (direction === undefined || direction.length === 0) {
      return []
    }
    if (direction.indexOf('双向') >= 0 || direction.indexOf('均能拍到') >= 0) {
      const axis: Array<number> = CameraDirectionEngine.bidirectionalAxis(direction)
      if (axis.length !== 2) {
        return []
      }
      return [[axis[0], axis[1]], [-axis[0], -axis[1]]]
    }
    const one: Array<number> = CameraDirectionEngine.parseCaptureVector(direction)
    return one.length === 2 ? [one] : []
  }

  /**
   * "南北双向" → 南北轴 (0,1)；"东西双向" → 东西轴 (1,0)；
   * 同时含两个轴（如"东西南北双向"）或没提方位 → 空数组，调用方退回整圆。
   */
  private static bidirectionalAxis(direction: string): Array<number> {
    const hasNS: boolean = direction.indexOf('北') >= 0 || direction.indexOf('南') >= 0
    const hasEW: boolean = direction.indexOf('东') >= 0 || direction.indexOf('西') >= 0
    if (hasNS && !hasEW) {
      return [0, 1]
    }
    if (hasEW && !hasNS) {
      return [1, 0]
    }
    return []
  }

  /**
   * 可拍半径（米）：所有点位类型统一返回 CAPTURE_REACH_M。
   *
   * 单向仍是扇形（同一半径、半角 35°），双向 / 拍向缺失仍是圆（同半径），
   * 只是半径不再由调用方传——调用方各带一个数字，正是口径漂移的来源。
   * 保留 circleRadiusM 形参只为不动 6 处调用点的签名，值一律忽略。
   */
  static captureReachM(direction: string | undefined, circleRadiusM: number): number {
    return CAPTURE_REACH_M
  }

  /**
   * 车相对镜头的位置是否落在可拍区域内。只管"车在哪"，"车往哪开"由 facingAngleDeg 把。
   *
   * 扇形：镜头前方 ≤ 可拍半径、偏离拍向 ≤ SECTOR_HALF_ANGLE_DEG。
   *   镜头侧方、正后方、斜后方的车不在区域内——设备拍不到它们。
   *   双向点位是两个反向扇形，落在任一个里面即算（不是整圆）。
   * 整圆：只有"双向"未指明轴向、或拍向缺失时才用，只看距离。
   * 压线（offset ≤ FACING_VIEW_MIN_OFFSET_M，约 5 米）时方位由噪声决定，一律按在区域内算。
   *
   * 参数 camToCar* 是"镜头 → 车"的单位向量。
   */
  static inCaptureZone(direction: string | undefined,
    camToCarEast: number, camToCarNorth: number,
    offsetM: number, circleRadiusM: number): boolean {
    if (offsetM > CameraDirectionEngine.captureReachM(direction, circleRadiusM)) {
      return false
    }
    if (direction === undefined || offsetM <= FACING_VIEW_MIN_OFFSET_M) {
      return true
    }
    const vecs: Array<Array<number>> = CameraDirectionEngine.parseCaptureVectors(direction)
    if (vecs.length === 0) {
      // "双向" 未指明轴向 / 拍向解析不出：退回整圆，只看距离
      return true
    }
    const tanHalf: number = Math.tan(SECTOR_HALF_ANGLE_RAD)
    for (let i = 0; i < vecs.length; i++) {
      const vec: Array<number> = vecs[i]
      const forward: number = camToCarEast * vec[0] + camToCarNorth * vec[1]
      if (forward < 0) {
        continue
      }
      const lateral: number = Math.abs(camToCarEast * vec[1] - camToCarNorth * vec[0])
      if (lateral <= forward * tanHalf) {
        return true
      }
    }
    return false
  }

  /**
   * 会不会被拍到 = 位置在可拍区域内 ∧ 行进方向与拍向夹角 < FACING_CONE_DEG。
   * 评估、红圈、清单三处共用的唯一口径；位置关已经把镜头视野角把住，
   * 这里行进方向只看 facingAngleDeg 的第 ① 步。
   *
   * 以下情况一律保守算拍到（宁可不漏）：拍向缺失 / "双向"未指明轴向（只看距离）；
   * 行进方向无效（facingAngleDeg 返回 0，按正对计）。
   */
  static isCaptured(direction: string | undefined,
    dirEast: number, dirNorth: number,
    camToCarEast: number, camToCarNorth: number,
    offsetM: number, circleRadiusM: number): boolean {
    if (!CameraDirectionEngine.inCaptureZone(direction, camToCarEast, camToCarNorth,
      offsetM, circleRadiusM)) {
      return false
    }
    return CameraDirectionEngine.facingAngleDeg(direction, dirEast, dirNorth)
      < CameraDirectionEngine.FACING_CONE_LIMIT_DEG
  }

  /** 正对锥角的半角（度）：facingAngleDeg 返回 < 它才算迎面驶入镜头 */
  static readonly FACING_CONE_LIMIT_DEG: number = FACING_CONE_DEG

  /** 单向镜头的视野半角（度），投影层求扇形边界交点时用 */
  static readonly SECTOR_HALF_ANGLE_LIMIT_DEG: number = SECTOR_HALF_ANGLE_DEG

  /**
   * 压线阈值（米）：可拍区域在它以内不辨方位。
   * 投影层求"压线小圆弧"与线段的交点时用——它与 inCaptureZone 必须同源，
   * 否则会出现"判定说命中、红圈画不出来"（历史 bug：卡片 3 个 / 红圈 0 个）。
   */
  static readonly VIEW_MIN_OFFSET_M: number = FACING_VIEW_MIN_OFFSET_M

  /**
   * 行进方向与拍向的夹角（度），0 = 正对镜头、90 = 垂直掠过、180 = 背向驶离。
   *
   * 【为什么还要单独暴露角度】isCaptured 只回答"算不算命中"，
   * 是布尔量；但搜索器需要"正对着拍 vs 斜着擦过"的梯度——
   * 两者都算命中，风险却差一个量级。夹角越接近 0，罚得越重，
   * 算法才会从"斜穿过去"挪到"横向彻底绕开"，而不是停在锥角边缘。
   *
   * 【双向取更小的那个角】"南北双向"有两个拍向，车朝北开时对北向镜头是 0°、
   * 对南向镜头是 180°，真实风险取 0°。此前对双向直接返回 0（按最坏情况），
   * 虽然"不漏判"但把东西向掠过的车也按正对罚，梯度失真。
   *
   * 拍向缺失 / 解析不出时仍返回 0（= 最坏情况，按正对计），
   * 与 isCaptured 的保守语义保持一致：宁可多罚，也不漏判。
   * 第 ② 步（镜头视野角）只给搜索器的风险梯度用；命中判定的位置关已由 inCaptureZone 把住。
   */
  static facingAngleDeg(direction: string | undefined,
    dirEast: number, dirNorth: number,
    camToCarEast?: number, camToCarNorth?: number, offsetM?: number): number {
    const vecs: Array<Array<number>> = CameraDirectionEngine.parseCaptureVectors(direction)
    if (vecs.length === 0) {
      return 0
    }
    // 行进方向无效时无从算夹角，按最坏情况（正对）处理
    if (!Number.isFinite(dirEast) || !Number.isFinite(dirNorth)
      || (dirEast === 0 && dirNorth === 0)) {
      return 0
    }
    const len: number = Math.sqrt(dirEast * dirEast + dirNorth * dirNorth)
    const hasView: boolean = offsetM !== undefined && offsetM > FACING_VIEW_MIN_OFFSET_M
      && camToCarEast !== undefined && camToCarNorth !== undefined
      && (camToCarEast !== 0 || camToCarNorth !== 0)
    const viewLen: number = hasView
      ? Math.sqrt((camToCarEast as number) * (camToCarEast as number)
        + (camToCarNorth as number) * (camToCarNorth as number)) : 0
    let best: number = 180
    for (let i = 0; i < vecs.length; i++) {
      const vec: Array<number> = vecs[i]
      // ① 行进方向 vs 拍向：车是否朝镜头拍的方向开
      const dot: number = (dirEast * vec[0] + dirNorth * vec[1]) / len
      let angle: number = Math.acos(Math.max(-1, Math.min(1, dot))) * 180 / Math.PI
      // ② 镜头视野：车相对镜头的方位（镜头→车）vs 拍向。
      //    横向偏移足够大时才算；压线（offset 太小）方向不稳，跳过只看 ①。
      if (hasView && viewLen > 0) {
        const viewDot: number = ((camToCarEast as number) * vec[0]
          + (camToCarNorth as number) * vec[1]) / viewLen
        const viewAngle: number = Math.acos(Math.max(-1, Math.min(1, viewDot))) * 180 / Math.PI
        // 两个锥角取更不利（更大）的那个：任一关过不去就是拍不到，
        // 但风险代价要按"最贴边的那一关"来罚，避免漏罚侧向擦过
        if (viewAngle > angle) {
          angle = viewAngle
        }
      }
      if (angle < best) {
        best = angle
      }
    }
    return best
  }

  /** 单个方位词 → 单位向量 [east, north]；非方位字返回空数组 */
  private static tokenVector(token: string): Array<number> {
    let e: number = 0
    let n: number = 0
    let matched: boolean = false
    const chars: string = token.trim()
    for (let i = 0; i < chars.length; i++) {
      const c: string = chars.charAt(i)
      if (c === '北') {
        n += 1
        matched = true
      } else if (c === '南') {
        n -= 1
        matched = true
      } else if (c === '东') {
        e += 1
        matched = true
      } else if (c === '西') {
        e -= 1
        matched = true
      }
    }
    if (!matched) {
      return []
    }
    const len: number = Math.sqrt(e * e + n * n)
    if (len <= 0) {
      return []
    }
    return [e / len, n / len]
  }
}
