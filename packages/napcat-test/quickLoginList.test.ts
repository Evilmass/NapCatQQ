import { afterEach, describe, expect, test, vi } from 'vitest';
import type { LoginListItem } from '../napcat-core/services/NodeIKernelLoginService';
import { createQuickLoginListRefresher, filterQuickLoginList } from '../napcat-core/helper/quick-login-list';
import { WebUiDataRuntime } from '../napcat-webui-backend/src/helper/Data';

vi.mock('@/napcat-webui-backend/index', () => ({
  WebUiConfig: {},
}));

const { QQGetLoginListNewHandler, QQGetQuickLoginListHandler } = await import('../napcat-webui-backend/src/api/QQLogin');

function makeLoginItem (uin: string, overrides: Partial<LoginListItem> = {}): LoginListItem {
  return {
    uin,
    uid: `u_${uin}`,
    nickName: `Nick_${uin}`,
    faceUrl: '',
    facePath: '',
    loginType: 1,
    isQuickLogin: true,
    isAutoLogin: false,
    ...overrides,
  };
}

function createMockRes () {
  const res: any = {
    statusCode: 200,
    payload: undefined as any,
    status (code: number) {
      this.statusCode = code;
      return this;
    },
    json (body: unknown) {
      this.payload = body;
      return this;
    },
    send (body: unknown) {
      this.payload = body;
      return this;
    },
  };
  return res;
}

describe('quickLoginList refresher', () => {
  afterEach(() => {
    vi.useRealTimers();
    WebUiDataRuntime.setQQQuickLoginList([]);
    WebUiDataRuntime.setQQNewLoginList([]);
    WebUiDataRuntime.setRefreshQuickLoginListCallback(async () => {});
  });

  test('filterQuickLoginList only keeps accounts with isQuickLogin === true', () => {
    const items = [
      makeLoginItem('10001', { isQuickLogin: true }),
      makeLoginItem('10002', { isQuickLogin: false }),
      makeLoginItem('10003', { isQuickLogin: true }),
    ];

    const { list, uins } = filterQuickLoginList(items);
    expect(list.map((i) => i.uin)).toEqual(['10001', '10003']);
    expect(uins).toEqual(['10001', '10003']);
  });

  test('refreshes cache after logging in a new account while keeping isQuickLogin filter', async () => {
    let currentList = [makeLoginItem('10001', { isQuickLogin: true })];
    const getLoginList = vi.fn(async () => ({
      result: 0,
      LocalLoginInfoList: currentList,
    }));

    let cachedNew: LoginListItem[] = [];
    let cachedUins: string[] = [];
    const refresh = createQuickLoginListRefresher({
      loginService: { getLoginList },
      onUpdated: (list, uins) => {
        cachedNew = list;
        cachedUins = uins;
      },
    });

    // 启动初始化：仅包含历史账号 A
    expect(await refresh()).toBe(true);
    expect(cachedUins).toEqual(['10001']);
    expect(cachedNew.map((i) => i.uin)).toEqual(['10001']);

    // 扫码/密码登录新账号 B，且存在不可快速登录账号 C
    currentList = [
      makeLoginItem('10001', { isQuickLogin: true }),
      makeLoginItem('20002', { isQuickLogin: true }),
      makeLoginItem('30003', { isQuickLogin: false }),
    ];

    expect(await refresh({ force: true })).toBe(true);
    expect(cachedUins).toEqual(['10001', '20002']);
    expect(cachedNew.map((i) => i.uin)).toEqual(['10001', '20002']);
  });

  test('deduplicates concurrent normal refreshes and schedules one follow-up for forced refresh', async () => {
    let resolveFirst!: (value: { result: number; LocalLoginInfoList: LoginListItem[]; }) => void;
    let callCount = 0;
    const getLoginList = vi.fn(() => {
      callCount += 1;
      if (callCount === 1) {
        return new Promise<{ result: number; LocalLoginInfoList: LoginListItem[]; }>((resolve) => {
          resolveFirst = resolve;
        });
      }
      return Promise.resolve({
        result: 0,
        LocalLoginInfoList: [
          makeLoginItem('10001', { isQuickLogin: true }),
          makeLoginItem('20002', { isQuickLogin: true }),
        ],
      });
    });

    let cachedUins: string[] = [];
    const refresh = createQuickLoginListRefresher({
      loginService: { getLoginList },
      onUpdated: (_list, uins) => {
        cachedUins = uins;
      },
    });

    // 两次并发普通刷新复用同一在途请求
    const p1 = refresh();
    const p2 = refresh();
    expect(getLoginList).toHaveBeenCalledTimes(1);

    // 登录成功事件在途期间触发强制刷新（多次合并为一次追加拉取）
    const pForce1 = refresh({ force: true });
    const pForce2 = refresh({ force: true });

    resolveFirst({
      result: 0,
      LocalLoginInfoList: [makeLoginItem('10001', { isQuickLogin: true })],
    });

    await Promise.all([p1, p2, pForce1, pForce2]);
    expect(getLoginList).toHaveBeenCalledTimes(2);
    expect(cachedUins).toEqual(['10001', '20002']);
  });

  test('preserves previous cache on error or timeout', async () => {
    vi.useFakeTimers();

    let mode: 'ok' | 'reject' | 'hang' = 'ok';
    const getLoginList = vi.fn(() => {
      if (mode === 'ok') {
        return Promise.resolve({
          result: 0,
          LocalLoginInfoList: [makeLoginItem('10001', { isQuickLogin: true })],
        });
      }
      if (mode === 'reject') {
        return Promise.reject(new Error('native error'));
      }
      return new Promise<{ result: number; LocalLoginInfoList: LoginListItem[]; }>(() => {});
    });

    let cachedUins: string[] = [];
    const onError = vi.fn();
    const refresh = createQuickLoginListRefresher({
      loginService: { getLoginList },
      onUpdated: (_list, uins) => {
        cachedUins = uins;
      },
      onError,
      timeoutMs: 1_000,
    });

    expect(await refresh()).toBe(true);
    expect(cachedUins).toEqual(['10001']);

    mode = 'reject';
    expect(await refresh()).toBe(false);
    expect(cachedUins).toEqual(['10001']);
    expect(onError).toHaveBeenCalledTimes(1);

    mode = 'hang';
    const hangPromise = refresh();
    await vi.advanceTimersByTimeAsync(1_000);
    expect(await hangPromise).toBe(false);
    expect(cachedUins).toEqual(['10001']);
    expect(onError).toHaveBeenCalledTimes(2);
  });

  test('GetQuickLoginListNew and GetQuickLoginList handlers refresh on demand and fall back to cache on error', async () => {
    let currentList = [makeLoginItem('10001', { isQuickLogin: true })];
    let shouldFail = false;

    const refresh = createQuickLoginListRefresher({
      loginService: {
        getLoginList: async () => {
          if (shouldFail) throw new Error('service unavailable');
          return { result: 0, LocalLoginInfoList: currentList };
        },
      },
      onUpdated: (list, uins) => {
        WebUiDataRuntime.setQQQuickLoginList(uins);
        WebUiDataRuntime.setQQNewLoginList(list);
      },
    });
    WebUiDataRuntime.setRefreshQuickLoginListCallback(async () => {
      await refresh();
    });

    const res1 = createMockRes();
    await QQGetLoginListNewHandler({} as any, res1, vi.fn());
    expect(res1.payload?.code).toBe(0);
    expect(res1.payload?.data.map((i: LoginListItem) => i.uin)).toEqual(['10001']);

    // 登录新账号 B 后，即使未重启，调用接口也会自动刷新
    currentList = [
      makeLoginItem('10001', { isQuickLogin: true }),
      makeLoginItem('20002', { isQuickLogin: true }),
      makeLoginItem('30003', { isQuickLogin: false }),
    ];

    const res2 = createMockRes();
    await QQGetLoginListNewHandler({} as any, res2, vi.fn());
    expect(res2.payload?.code).toBe(0);
    expect(res2.payload?.data.map((i: LoginListItem) => i.uin)).toEqual(['10001', '20002']);

    const res3 = createMockRes();
    await QQGetQuickLoginListHandler({} as any, res3, vi.fn());
    expect(res3.payload?.code).toBe(0);
    expect(res3.payload?.data).toEqual(['10001', '20002']);

    // 刷新异常时回退到已有缓存，不破坏接口响应
    shouldFail = true;
    const res4 = createMockRes();
    await QQGetLoginListNewHandler({} as any, res4, vi.fn());
    expect(res4.payload?.code).toBe(0);
    expect(res4.payload?.data.map((i: LoginListItem) => i.uin)).toEqual(['10001', '20002']);
  });
});
