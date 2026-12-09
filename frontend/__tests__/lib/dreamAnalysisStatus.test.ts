import fs from "fs";
import path from "path";
import {
  AUDIO_PLACEHOLDER_CONTENT,
  isAnalysisFailed,
  isAudioPlaceholderContent,
} from "@/lib/dreamAnalysisStatus";

describe("dreamAnalysisStatus", () => {
  it("仮の文は、バックエンドの AnalyzeDreamJob::AUDIO_PLACEHOLDER_CONTENT と同じ", () => {
    const jobSource = fs.readFileSync(
      path.resolve(__dirname, "../../../backend/app/jobs/analyze_dream_job.rb"),
      "utf8"
    );
    const match = jobSource.match(/AUDIO_PLACEHOLDER_CONTENT\s*=\s*"([^"]+)"/);
    expect(match?.[1]).toBe(AUDIO_PLACEHOLDER_CONTENT);
  });

  it("failed のときだけ失敗とみなす", () => {
    expect(isAnalysisFailed({ analysis_status: "failed" })).toBe(true);
    expect(isAnalysisFailed({ analysis_status: "pending" })).toBe(false);
    expect(isAnalysisFailed({ analysis_status: "done" })).toBe(false);
    expect(isAnalysisFailed({ analysis_status: undefined })).toBe(false);
  });

  it("本文が仮の文と完全に同じときだけ仮の文とみなす", () => {
    expect(isAudioPlaceholderContent(AUDIO_PLACEHOLDER_CONTENT)).toBe(true);
    expect(isAudioPlaceholderContent(`${AUDIO_PLACEHOLDER_CONTENT} つづき`)).toBe(false);
    expect(isAudioPlaceholderContent("")).toBe(false);
    expect(isAudioPlaceholderContent(undefined)).toBe(false);
  });
});
