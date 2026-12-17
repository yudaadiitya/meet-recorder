import { convertFileSrc, invoke, isTauri as tauriIsTauri } from "@tauri-apps/api/core";

export interface MeetingRow {
  id: string;
  title: string;
  date: string;
  duration_min: number | null;
  app: string;
  visibility: string | null;
  has_summary: boolean;
  action_items: number;
}

export interface IndexedChapter {
  index: number;
  title: string;
  start: string;
  end: string;
  summary: string;
}

export interface ActionItem {
  id: string;
  title: string;
  description: string;
  mentioned_owner: string | null;
  due: string | null;
  target: string;
  priority: string | null;
  done: boolean;
  include: boolean;
  evidence: { quote: string; at: string };
}

export interface SummaryDoc {
  status: string;
  title?: string;
  summary: string[];
  summary_at?: string[];
  chapters: IndexedChapter[];
  decisions: string[];
  action_items: ActionItem[];
  error?: string;
}

export interface DisplayLine {
  id: number;
  at: string;
  start: number;
  end: number;
  label: string;
  speaker: string;
  text: string;
  off_record: boolean;
}

export interface VoiceSuggestion {
  labels: string[];
  name: string;
  score: number;
}

export interface MeetingDetailPayload {
  row: MeetingRow;
  attendees: string[];
  summary: SummaryDoc | null;
  chapters: IndexedChapter[];
  lines: DisplayLine[];
  labels: string[];
  voice_suggestions: VoiceSuggestion[];
}

export interface SearchHit {
  meeting_id: string;
  title: string;
  date: string;
  where: string;
  text: string;
  at?: string;
  speaker?: string;
  owner?: string;
}

export interface ActionItemRow {
  id: string;
  meeting_id: string;
  meeting: string;
  date: string;
  title: string;
  description: string;
  owner: string | null;
  due: string | null;
  priority: string | null;
  done: boolean;
  quote: string;
  at: string;
  level: "high" | "medium" | "low";
}

export interface AskResult {
  ok: boolean;
  status: string;
  answer: string;
  sources: { meeting_id: string; note: string }[];
  error?: string | null;
}

export interface DraftResult {
  ok: boolean;
  status: string;
  message: string;
  owner?: string | null;
  error?: string | null;
}

export interface Settings {
  schema: string;
  user_name: string | null;
  external_sessions_dir: string | null;
  models_dir: string | null;
  retention_days: number;
  detect_apps: string[];
  detect_confirmed: boolean;
  summary_engine: string;
  api_model: string;
  openai_base_url: string;
  openai_model: string;
  redact: boolean;
  summary_language: string;
  stt_language: string | null;
  ui_language: string | null;
  calendar_ics_path: string | null;
  voice_suggest: boolean | null;
}

export interface CalendarEvent {
  uid: string;
  title: string;
  start: string;
  end: string | null;
  start_display: string;
  attendees: string[];
  location: string | null;
  url: string | null;
}

export interface McpConfigPayload {
  mcpServers: {
    meetrecorder: {
      command: string;
      args: string[];
    };
  };
}

export interface ModelStatus {
  id: string;
  group: string;
  name: string;
  installed: boolean;
  size: number;
  partial_bytes: number;
  path: string;
}

export interface DetectedMeetingApp {
  app_id: string;
  display_name: string;
  process_name: string;
}

export interface RecordingChangedEvent {
  recording: boolean;
  session_id: string | null;
}

export interface ModelDownloadProgressEvent {
  model_id: string;
  downloaded: number;
  total: number;
  percent: number;
}

export interface CaptureCapabilities {
  os: string;
  backend_name: string;
  supports_system_audio: boolean;
  supports_process_isolation: boolean;
}

export interface SystemHealth {
  os: string;
  audio_backend: string;
  supports_system_audio: boolean;
  whisper_backend: string;
  whisper_cli_path: string | null;
  installed_whisper_models: number;
  ai_engine: string;
  ai_model: string;
  sessions_root: string;
  models_dir: string;
  warnings: string[];
}

export interface RecordingStatus {
  recording: boolean;
  session_id: string | null;
  elapsed_secs: number;
  mic_level: number;
  system_level: number;
  system_audio_active: boolean;
  system_audio_note: string | null;
}

export interface MeetingAudioFiles {
  mic_path: string | null;
  system_path: string | null;
}

export interface TranscriptSegment {
  id?: number;
  start: number;
  end: number;
  text: string;
  speaker: string;
}

export interface TranscriptDoc {
  schema: string;
  session_id: string;
  title?: string | null;
  attendees: string[];
  segments: TranscriptSegment[];
}

export interface SummaryTemplate {
  id: string;
  name: string;
  description: string;
  instructions: string;
  builtin: boolean;
}

export interface RoutineRule {
  id: string;
  name: string;
  enabled: boolean;
  match_title: string | null;
  match_app: string | null;
  match_visibility: string | null;
  template_id: string | null;
  export_dir: string | null;
  export_format: string;
}

export interface RoutineExport {
  rule_id: string;
  rule_name: string;
  path: string;
  format: string;
}

export interface RoutineRunReport {
  meeting_id: string;
  matched_rules: string[];
  template_id: string | null;
  exported: RoutineExport[];
  errors: string[];
}

export const isTauri = () =>
  typeof window !== "undefined" && (tauriIsTauri() || "__TAURI_INTERNALS__" in window);

export const toAssetUrl = (filePath: string) =>
  isTauri() ? convertFileSrc(filePath) : filePath;

export const api = {
  async listMeetings(days?: number, query?: string): Promise<MeetingRow[]> {
    if (!isTauri()) return [];
    return invoke("list_meetings", { days: days ?? null, query: query ?? null, includePrivate: false });
  },
  async getMeetingDetail(meetingId: string): Promise<MeetingDetailPayload> {
    return invoke("get_meeting_detail", { meetingId, includePrivate: true });
  },
  async searchLibrary(query: string): Promise<SearchHit[]> {
    if (!isTauri()) return [];
    return invoke("search_library", { query, days: 90, includePrivate: false });
  },
  async listAttention(includeDone = false, days = 30): Promise<ActionItemRow[]> {
    if (!isTauri()) return [];
    return invoke("list_attention", { days, includeDone, includePrivate: false });
  },
  async askAi(question: string): Promise<AskResult> {
    return invoke("ask_ai", { question, days: 60, includePrivate: false });
  },
  async draftFollowup(meetingId: string, itemId: string, previous?: string): Promise<DraftResult> {
    return invoke("draft_followup_cmd", { meetingId, itemId, previous: previous ?? null });
  },
  async toggleActionDone(meetingId: string, itemId: string, done: boolean): Promise<void> {
    return invoke("toggle_action_done", { meetingId, itemId, done });
  },
  async renameSpeaker(meetingId: string, label: string, name: string): Promise<void> {
    return invoke("rename_speaker", { meetingId, label, name });
  },
  async toggleOffRecord(meetingId: string, start: number, end: number, text: string, offRecord: boolean): Promise<void> {
    return invoke("toggle_off_record", { meetingId, start, end, text, offRecord });
  },
  async exportMeeting(meetingId: string, format: "md" | "html", chapter?: number): Promise<string> {
    return invoke("export_meeting_text", { meetingId, format, chapter: chapter ?? null });
  },
  async getSettings(): Promise<Settings> {
    if (!isTauri()) {
      return {
        schema: "meetrec.settings.v1",
        user_name: null,
        external_sessions_dir: null,
        models_dir: null,
        retention_days: 30,
        detect_apps: [],
        detect_confirmed: false,
        summary_engine: "openai_compat",
        api_model: "claude-sonnet-5-5",
        openai_base_url: "http://localhost:11434/v1",
        openai_model: "llama3.1",
        redact: true,
        summary_language: "en",
        stt_language: "auto",
        ui_language: null,
        calendar_ics_path: null,
        voice_suggest: false,
      };
    }
    return invoke("get_settings");
  },
  async updateSettings(settings: Settings): Promise<Settings> {
    return invoke("update_settings", { settings });
  },
  async probeEngine(): Promise<{ state: string; detail: string }> {
    return invoke("probe_engine");
  },
  async getModelsStatus(): Promise<ModelStatus[]> {
    if (!isTauri()) return [];
    return invoke("get_models_status");
  },
  async getPlatformInfo(): Promise<CaptureCapabilities> {
    if (!isTauri()) {
      return { os: "web-preview", backend_name: "Preview", supports_system_audio: false, supports_process_isolation: false };
    }
    return invoke("get_platform_info");
  },
  async getSystemHealth(): Promise<SystemHealth> {
    if (!isTauri()) {
      return {
        os: "web-preview",
        audio_backend: "Preview",
        supports_system_audio: false,
        whisper_backend: "whisper-cli",
        whisper_cli_path: null,
        installed_whisper_models: 0,
        ai_engine: "openai_compat",
        ai_model: "llama3.1",
        sessions_root: "-",
        models_dir: "-",
        warnings: [],
      };
    }
    return invoke("get_system_health");
  },
  async importWav(wavPath: string, title?: string, visibility?: string): Promise<string> {
    return invoke("import_wav_cmd", {
      wavPath,
      title: title ?? null,
      visibility: visibility ?? null,
    });
  },
  async startRecording(title?: string, visibility?: string): Promise<string> {
    return invoke("start_recording", { title: title ?? null, visibility: visibility ?? null });
  },
  async stopRecording(): Promise<string> {
    return invoke("stop_recording");
  },
  async detectRunningMeetings(): Promise<DetectedMeetingApp[]> {
    if (!isTauri()) return [];
    return invoke("detect_running_meetings_cmd");
  },
  async recordingStatus(): Promise<RecordingStatus> {
    if (!isTauri()) {
      return {
        recording: false,
        session_id: null,
        elapsed_secs: 0,
        mic_level: 0,
        system_level: 0,
        system_audio_active: false,
        system_audio_note: null,
      };
    }
    return invoke("recording_status");
  },
  async getMeetingAudioFiles(meetingId: string): Promise<MeetingAudioFiles> {
    if (!isTauri()) {
      return { mic_path: null, system_path: null };
    }
    return invoke("get_meeting_audio_files", { meetingId });
  },
  async summarizeMeeting(meetingId: string, templateId?: string): Promise<SummaryDoc> {
    return invoke("summarize_meeting", { meetingId, templateId: templateId ?? null });
  },
  async transcribeMeeting(meetingId: string): Promise<TranscriptDoc> {
    return invoke("transcribe_meeting", { meetingId });
  },
  async downloadModel(modelId: string): Promise<ModelStatus> {
    return invoke("download_model_cmd", { modelId });
  },
  async listTemplates(): Promise<SummaryTemplate[]> {
    if (!isTauri()) {
      return [
        { id: "default", name: "Default", description: "General work meeting summary", instructions: "", builtin: true },
        { id: "one_on_one", name: "1-on-1", description: "Check-ins, feedback, and growth", instructions: "", builtin: true },
        { id: "standup", name: "Daily Standup", description: "Yesterday/today/blockers", instructions: "", builtin: true },
        { id: "client_call", name: "Client / Sales Call", description: "Client needs, pricing, next steps", instructions: "", builtin: true },
        { id: "design_review", name: "Design Review", description: "Proposals, trade-offs, decisions", instructions: "", builtin: true },
      ];
    }
    return invoke("list_templates");
  },
  async saveTemplate(template: SummaryTemplate): Promise<SummaryTemplate> {
    return invoke("save_template", { template });
  },
  async deleteTemplate(id: string): Promise<void> {
    return invoke("delete_template", { id });
  },
  async listRoutines(): Promise<RoutineRule[]> {
    if (!isTauri()) return [];
    return invoke("list_routines");
  },
  async saveRoutine(rule: RoutineRule): Promise<RoutineRule> {
    return invoke("save_routine", { rule });
  },
  async deleteRoutine(id: string): Promise<void> {
    return invoke("delete_routine", { id });
  },
  async runRoutines(meetingId: string): Promise<RoutineRunReport> {
    return invoke("run_routines_cmd", { meetingId });
  },
  async getSecretsText(): Promise<string> {
    if (!isTauri()) return "";
    return invoke("get_secrets_text");
  },
  async saveSecretsText(content: string): Promise<void> {
    return invoke("save_secrets_text", { content });
  },
  async getVocabularyText(): Promise<string> {
    if (!isTauri()) return "";
    return invoke("get_vocabulary_text");
  },
  async saveVocabularyText(content: string): Promise<void> {
    return invoke("save_vocabulary_text", { content });
  },
  async getMcpConfig(): Promise<McpConfigPayload> {
    if (!isTauri()) {
      return {
        mcpServers: {
          meetrecorder: {
            command: "meetrec",
            args: ["mcp"],
          },
        },
      };
    }
    return invoke("get_mcp_config");
  },
  async listUpcomingSchedule(days = 7): Promise<CalendarEvent[]> {
    if (!isTauri()) return [];
    return invoke("list_upcoming_schedule", { days });
  },
};
