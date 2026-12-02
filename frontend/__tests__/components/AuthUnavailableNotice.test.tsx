import { render, screen, fireEvent } from "@testing-library/react";
import AuthUnavailableNotice from "@/app/components/AuthUnavailableNotice";

const mockUseAuth = jest.fn();
jest.mock("@/context/AuthContext", () => ({
  __esModule: true,
  useAuth: () => mockUseAuth(),
}));

const retryAuth = jest.fn();

function setAuth(authStatus: string, authUnavailable: boolean) {
  mockUseAuth.mockReturnValue({ authStatus, authUnavailable, retryAuth });
}

beforeEach(() => {
  retryAuth.mockReset();
});

describe("AuthUnavailableNotice", () => {
  it.each([
    ["checking", false],
    ["authenticated", false],
    ["unauthenticated", false],
  ])("authStatus=%s・上限前は何も出さない", (status, unavailable) => {
    setAuth(status, unavailable as boolean);
    const { container } = render(<AuthUnavailableNotice />);
    expect(container).toBeEmptyDOMElement();
  });

  it("上限に達したら、夢が消えていないことと「もう一度試す」を出す", () => {
    setAuth("checking", true);
    render(<AuthUnavailableNotice />);
    expect(screen.getByRole("alert")).toHaveTextContent("記録した夢も 消えていません");
    expect(screen.getByRole("button", { name: "もう一度試す" })).toBeEnabled();
  });

  it("押すと retryAuth を1回呼び、確認中はボタンを止める（連打しても増えない）", () => {
    setAuth("checking", true);
    const { rerender } = render(<AuthUnavailableNotice />);
    fireEvent.click(screen.getByRole("button", { name: "もう一度試す" }));
    expect(retryAuth).toHaveBeenCalledTimes(1);

    // retryAuth により authUnavailable が false に戻り、確認中になる
    setAuth("checking", false);
    rerender(<AuthUnavailableNotice />);
    const button = screen.getByRole("button", { name: "かくにんちゅう…" });
    expect(button).toBeDisabled();
    fireEvent.click(button);
    expect(retryAuth).toHaveBeenCalledTimes(1);
  });

  it("確認に成功したら案内を消す", () => {
    setAuth("checking", true);
    const { rerender, container } = render(<AuthUnavailableNotice />);
    fireEvent.click(screen.getByRole("button", { name: "もう一度試す" }));
    setAuth("authenticated", false);
    rerender(<AuthUnavailableNotice />);
    expect(container).toBeEmptyDOMElement();
  });

  it("また上限に達したら、ボタンを押せる状態に戻す", () => {
    setAuth("checking", true);
    const { rerender } = render(<AuthUnavailableNotice />);
    fireEvent.click(screen.getByRole("button", { name: "もう一度試す" }));
    setAuth("checking", false);
    rerender(<AuthUnavailableNotice />);
    setAuth("checking", true);
    rerender(<AuthUnavailableNotice />);
    expect(screen.getByRole("button", { name: "もう一度試す" })).toBeEnabled();
  });
});
