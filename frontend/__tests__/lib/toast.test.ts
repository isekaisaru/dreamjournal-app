/**
 * lib/toast.ts は react-hot-toast を「初めて使うときだけ」読み込む薄いラッパー。
 * 初回表示を軽くするための仕組みなので、次の 3 点が崩れないことを確かめる。
 * 1. 呼び出しの引数がそのまま react-hot-toast に渡る
 * 2. 読み込みが終わる前に続けて呼んでも、すべての呼び出しが順番どおり届く
 * 3. promise() は元の Promise の結果をそのまま返す
 */

const mockToast = Object.assign(jest.fn(), {
  success: jest.fn(),
  error: jest.fn(),
  loading: jest.fn(),
  dismiss: jest.fn(),
  remove: jest.fn(),
  custom: jest.fn(),
  // 受け取った Promise をそのまま返す（本物と同じ）
  promise: jest.fn((...args: unknown[]) => args[0]),
});

jest.mock("react-hot-toast", () => ({
  __esModule: true,
  toast: mockToast,
  default: mockToast,
}));

// 動的 import の .then() が終わるまで待つ
const flushPromises = () => new Promise((resolve) => setTimeout(resolve, 0));

describe("lib/toast", () => {
  beforeEach(() => {
    jest.clearAllMocks();
  });

  it("success / error / loading / dismiss / remove が引数をそのまま渡す", async () => {
    const { toast } = await import("@/lib/toast");

    toast.success("保存しました", { id: "save" });
    toast.error("失敗しました");
    toast.loading("読み込み中");
    toast.dismiss("save");
    toast.remove("save");
    await flushPromises();

    expect(mockToast.success).toHaveBeenCalledWith("保存しました", {
      id: "save",
    });
    expect(mockToast.error).toHaveBeenCalledWith("失敗しました");
    expect(mockToast.loading).toHaveBeenCalledWith("読み込み中");
    expect(mockToast.dismiss).toHaveBeenCalledWith("save");
    expect(mockToast.remove).toHaveBeenCalledWith("save");
  });

  it("読み込みを待たずに続けて呼んでも、順番どおりにすべて届く", async () => {
    const { toast, custom } = await import("@/lib/toast");

    toast.success("1");
    toast.success("2");
    custom("3");
    // まだ読み込みの完了を待っていないので、この時点では届いていない
    expect(mockToast.success).not.toHaveBeenCalled();

    await flushPromises();

    expect(mockToast.success.mock.calls).toEqual([["1"], ["2"]]);
    expect(mockToast.custom).toHaveBeenCalledWith("3");
  });

  it("promise() は元の Promise の結果を返し、メッセージを渡す", async () => {
    const { promise } = await import("@/lib/toast");
    const messages = { loading: "送信中", success: "完了", error: "失敗" };

    await expect(promise(Promise.resolve(42), messages)).resolves.toBe(42);
    expect(mockToast.promise).toHaveBeenCalledWith(
      expect.any(Promise),
      messages
    );
  });
});
