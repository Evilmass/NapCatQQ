import type { LoginListItem, NodeIKernelLoginService } from '@/napcat-core/services/NodeIKernelLoginService';

export interface QuickLoginListRefresherOptions {
  loginService: Pick<NodeIKernelLoginService, 'getLoginList'>;
  onUpdated: (quickLoginList: LoginListItem[], quickLoginUins: string[]) => void;
  onError?: (error: unknown) => void;
  timeoutMs?: number;
}

export interface QuickLoginListRefreshOptions {
  /**
   * 若当前已有拉取请求在途，是否在其完成后追加一次最新拉取。
   * 适用于登录成功、登录记录变更等状态切换事件，避免复用登录前的旧快照。
   */
  force?: boolean;
}

export type QuickLoginListRefresher = (options?: QuickLoginListRefreshOptions) => Promise<boolean>;

/**
 * 过滤并提取可用于快速登录的账号列表与 QQ 号列表。
 * 保持仅保留 isQuickLogin === true 的账号，避免将不可快速登录的历史记录暴露为可快速登录项。
 */
export function filterQuickLoginList (items: LoginListItem[]): {
  list: LoginListItem[];
  uins: string[];
} {
  const list = items.filter((item) => item?.isQuickLogin === true);
  const uins = list.map((item) => item.uin.toString());
  return { list, uins };
}

/**
 * 创建快速登录列表刷新器：
 * - 统一调用 loginService.getLoginList() 并按 isQuickLogin 过滤；
 * - 并发去重，同时支持状态变更事件通过 force: true 避免读到登录前快照；
 * - 带超时与错误兜底，失败时不清空已有缓存。
 */
export function createQuickLoginListRefresher ({
  loginService,
  onUpdated,
  onError,
  timeoutMs = 3_000,
}: QuickLoginListRefresherOptions): QuickLoginListRefresher {
  let inFlight: Promise<boolean> | null = null;
  let pendingForce: Promise<boolean> | null = null;

  const runFetch = async (): Promise<boolean> => {
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const request = Promise.resolve(loginService.getLoginList());
      // 超时后原生请求若晚些 reject，防止触发未处理的 unhandledRejection
      request.catch(() => {});

      const res = timeoutMs > 0
        ? await Promise.race([
          request,
          new Promise<never>((_resolve, reject) => {
            timer = setTimeout(() => {
              reject(new Error(`获取快速登录列表超时（${timeoutMs}ms）`));
            }, timeoutMs);
          }),
        ])
        : await request;

      if (!Array.isArray(res?.LocalLoginInfoList)) {
        throw new Error('loginService.getLoginList 返回的 LocalLoginInfoList 无效');
      }

      const { list, uins } = filterQuickLoginList(res.LocalLoginInfoList);
      onUpdated(list, uins);
      return true;
    } catch (error) {
      onError?.(error);
      return false;
    } finally {
      if (timer !== undefined) {
        clearTimeout(timer);
      }
    }
  };

  const refresh: QuickLoginListRefresher = (options?: QuickLoginListRefreshOptions) => {
    if (!inFlight) {
      inFlight = runFetch().finally(() => {
        inFlight = null;
      });
      return inFlight;
    }
    if (options?.force) {
      if (!pendingForce) {
        pendingForce = inFlight.then(() => {
          pendingForce = null;
          return refresh();
        });
      }
      return pendingForce;
    }
    return inFlight;
  };

  return refresh;
}
