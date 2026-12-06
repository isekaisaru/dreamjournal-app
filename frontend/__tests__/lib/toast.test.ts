/**
 * lib/toast.ts は react-hot-toast を「初めて使うときだけ」読み込む薄いラッパー。
 * 初回表示を軽くするための仕組みなので、次の 4 点が崩れないことを確かめる。
 * 1. ラッパーを import しただけでは react-hot-toast を読み込まない
 * 2. 呼び出しの引数がそのまま react-hot-toast に渡る
 * 3. 初回読み込みの途中に続けて呼んでも、すべての呼び出しが順番どおり届く
 * 4. promise() は元の Promise の結果をそのまま返す
 *
 * テストごとに jest.resetModules() でモジュールを作り直し、
 * 毎回「まだ何も読み込んでいない状態」から確かめる。
 */

// どのメソッドがどの順で呼ばれたかを 1 本の記録にまとめる
const mockCallLog: Array<[string, unknown[]]> = [];
let mockLoadCount = 0;

const recordAs =
  (name: string) =>
  (...args: unknown[]) => {
    mockCallLog.push([name, args]);
  };

const mockToast = {
  success: jest.fn(recordAs("success")),
  error: jest.fn(recordAs("error")),
  loading: jest.fn(recordAs("loading")),
  dismiss: jest.fn(recordAs("dismiss")),
  remove: jest.fn(recordAs("remove")),
  custom: jest.fn(recordAs("custom")),
  // 受け取った Promise をそのまま返す（本物と同じ）
  promise: jest.fn((...args: unknown[]) => args[0]),
};

jest.mock("react-hot-toast", () => {
  // resetModules のあと、最初に読み込まれたときだけ実行される
  mockLoadCount += 1;
  return { __esModule: true, toast: mockToast, default: mockToast };
});

// 動的 import の .then() が終わるまで待つ
const flushPromises = () => new Promise((resolve) => setTimeout(resolve, 0));

const loadWrapper = () => import("@/lib/toast");

describe("lib/toast", () => {
  beforeEach(() => {
    jest.resetModules();
    jest.clearAllMocks();
    mockCallLog.length = 0;
    mockLoadCount = 0;
  });

  it("import しただけでは react-hot-toast を読み込まない", async () => {
    await loadWrapper();
    await flushPromises();

    expect(mockLoadCount).toBe(0);
  });

  it("success / error / loading / dismiss / remove が引数をそのまま渡す", async () => {
    const { toast } = await loadWrapper();

    toast.success("保存しました", { id: "save" });
    toast.error("失敗しました");
    toast.loading("読み込み中");
    toast.dismiss("save");
    toast.remove("save");
    await flushPromises();

    expect(mockCallLog).toEqual([
      ["success", ["保存しました", { id: "save" }]],
      ["error", ["失敗しました"]],
      ["loading", ["読み込み中"]],
      ["dismiss", ["save"]],
      ["remove", ["save"]],
    ]);
  });

  it("初回読み込みの途中に続けて呼んでも、順番どおりにすべて届く", async () => {
    const { toast, custom } = await loadWrapper();
    expect(mockLoadCount).toBe(0);

    toast.success("1");
    custom("2");
    toast.success("3");
    // 読み込みの完了をまだ待っていないので、この時点では届いていない
    expect(mockCallLog).toEqual([]);

    await flushPromises();

    expect(mockLoadCount).toBe(1);
    expect(mockCallLog).toEqual([
      ["success", ["1"]],
      ["custom", ["2"]],
      ["success", ["3"]],
    ]);
  });

  it("promise() は元の Promise の結果を返し、メッセージを渡す", async () => {
    const { promise } = await loadWrapper();
    const messages = { loading: "送信中", success: "完了", error: "失敗" };

    await expect(promise(Promise.resolve(42), messages)).resolves.toBe(42);
    expect(mockToast.promise).toHaveBeenCalledWith(
      expect.any(Promise),
      messages
    );
  });
});
