import { useEffect, useMemo, useRef, useState } from "react";
import { listen, UnlistenFn } from "@tauri-apps/api/event";
import {
  BookOpen,
  Calendar,
  Check,
  CheckCircle2,
  Copy,
  Download,
  EyeOff,
  FileText,
  FolderOutput,
  Lightbulb,
  Lock,
  Mic,
  Monitor,
  Moon,
  Pencil,
  Plus,
  Printer,
  RefreshCw,
  Search,
  Send,
  Settings as SettingsIcon,
  Sparkles,
  Square,
  Sun,
  Terminal,
  Trash2,
  Upload,
  Users,
  Volume2,
  X,
} from "lucide-react";
import {
  ActionItemRow,
  api,
  AskResult,
  CalendarEvent,
  CaptureCapabilities,
  DetectedMeetingApp,
  DraftResult,
  isTauri,
  McpConfigPayload,
  MeetingAudioFiles,
  MeetingDetailPayload,
  MeetingRow,
  ModelDownloadProgressEvent,
  ModelStatus,
  RecordingChangedEvent,
  RecordingStatus,
  RoutineRule,
  SearchHit,
  Settings,
  SummaryTemplate,
  SystemHealth,
  toAssetUrl,
} from "./api";
import { AiOrb, OrbState } from "./components/AiOrb";
import { I18nKey, resolveUiLang, t } from "./i18n";

type ViewTab = "home" | "attention" | "meeting" | "settings";
type SettingsSubTab = "general" | "privacy" | "mcp" | "templates" | "routines";
type ThemeMode = "system" | "light" | "dark";

const DETECT_APP_CHOICES = [
  "Zoom",
  "Google Meet",
  "Microsoft Teams",
  "Slack",
  "Discord",
  "Lark",
  "Webex",
  "FaceTime",
] as const;

const SPEAKER_COLORS = [
  "#2563eb",
  "#059669",
  "#d97706",
  "#7c3aed",
  "#db2777",
  "#0891b2",
  "#ea580c",
  "#4f46e5",
];

function formatTalkDuration(secs: number): string {
  const rounded = Math.max(0, Math.round(secs));
  const mins = Math.floor(rounded / 60);
  const rem = rounded % 60;
  if (mins === 0) return `${rem}s`;
  return `${mins}m ${String(rem).padStart(2, "0")}s`;
}

function formatHms(secs: number): string {
  const total = Math.max(0, Math.floor(secs));
  const h = String(Math.floor(total / 3600)).padStart(2, "0");
  const m = String(Math.floor((total % 3600) / 60)).padStart(2, "0");
  const s = String(total % 60).padStart(2, "0");
  return `${h}:${m}:${s}`;
}

export default function App() {
  const [tab, setTab] = useState<ViewTab>("home");
  const [theme, setTheme] = useState<ThemeMode>(
    () => (localStorage.getItem("meetrec-theme") as ThemeMode) || "system"
  );
  const [meetings, setMeetings] = useState<MeetingRow[]>([]);
  const [attention, setAttention] = useState<ActionItemRow[]>([]);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [detail, setDetail] = useState<MeetingDetailPayload | null>(null);
  const [searchQuery, setSearchQuery] = useState("");
  const [searchHits, setSearchHits] = useState<SearchHit[]>([]);

  // Ask AI state
  const [question, setQuestion] = useState("");
  const [asking, setAsking] = useState(false);
  const [askResult, setAskResult] = useState<AskResult | null>(null);

  // Attention & Follow-up draft state
  const [levelTab, setLevelTab] = useState<"all" | "high" | "medium" | "low">("all");
  const [actionStatusFilter, setActionStatusFilter] = useState<"open" | "done" | "all">("open");
  const [actionOwnerFilter, setActionOwnerFilter] = useState<string>("");
  const [actionSearch, setActionSearch] = useState<string>("");
  const [draftTarget, setDraftTarget] = useState<ActionItemRow | null>(null);
  const [draft, setDraft] = useState<DraftResult | null>(null);
  const [drafting, setDrafting] = useState(false);

  // Detail chapter filter / jump + local audio playback
  const [activeLineId, setActiveLineId] = useState<number | null>(null);
  const [audioFiles, setAudioFiles] = useState<MeetingAudioFiles>({ mic_path: null, system_path: null });
  const [audioTrack, setAudioTrack] = useState<"system" | "mic">("system");
  const audioRef = useRef<HTMLAudioElement | null>(null);
  const pendingSeekRef = useRef<number | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  // Settings & health state
  const [settings, setSettings] = useState<Settings | null>(null);
  const [settingsTab, setSettingsTab] = useState<SettingsSubTab>("general");
  const [models, setModels] = useState<ModelStatus[]>([]);
  const [platform, setPlatform] = useState<CaptureCapabilities | null>(null);
  const [health, setHealth] = useState<SystemHealth | null>(null);
  const [probeMsg, setProbeMsg] = useState<string | null>(null);
  const [downloadingModelId, setDownloadingModelId] = useState<string | null>(null);
  const [downloadProgress, setDownloadProgress] = useState<ModelDownloadProgressEvent | null>(null);
  const [detectedApps, setDetectedApps] = useState<DetectedMeetingApp[]>([]);
  const [dismissedApps, setDismissedApps] = useState<string[]>([]);

  // Templates, routines, schedule, privacy/vocab, MCP & onboarding state
  const [templates, setTemplates] = useState<SummaryTemplate[]>([]);
  const [selectedTemplateId, setSelectedTemplateId] = useState<string>("");
  const [tplDraft, setTplDraft] = useState<SummaryTemplate | null>(null);
  const [routines, setRoutines] = useState<RoutineRule[]>([]);
  const [routineDraft, setRoutineDraft] = useState<RoutineRule | null>(null);
  const [scheduleEvents, setScheduleEvents] = useState<CalendarEvent[]>([]);
  const [secretsText, setSecretsText] = useState<string>("");
  const [vocabularyText, setVocabularyText] = useState<string>("");
  const [savingSecrets, setSavingSecrets] = useState(false);
  const [savingVocab, setSavingVocab] = useState(false);
  const [mcpConfig, setMcpConfig] = useState<McpConfigPayload | null>(null);
  const [onboardingDismissed, setOnboardingDismissed] = useState(false);

  // Inline speaker rename state
  const [editingSpeaker, setEditingSpeaker] = useState<{
    label: string;
    context: string;
    value: string;
  } | null>(null);

  // Import WAV dialog state
  const [importOpen, setImportOpen] = useState(false);
  const [importPath, setImportPath] = useState("");
  const [importTitle, setImportTitle] = useState("");
  const [importTranscribe, setImportTranscribe] = useState(true);
  const [importing, setImporting] = useState(false);

  // Recording & processing state
  const [recStatus, setRecStatus] = useState<RecordingStatus>({
    recording: false,
    session_id: null,
    elapsed_secs: 0,
    mic_level: 0,
    system_level: 0,
    system_audio_active: false,
    system_audio_note: null,
  });
  const [recBusy, setRecBusy] = useState(false);
  const [summarizing, setSummarizing] = useState(false);
  const [transcribing, setTranscribing] = useState(false);
  const startingFromUiRef = useRef(false);
  const stoppingFromUiRef = useRef(false);
  const finalizeStoppedRef = useRef<(sessionId: string) => Promise<void>>(async () => {});
  const noticeStartedRef = useRef<(sessionId: string) => void>(() => {});

  // Apply light/dark/system theme cleanly
  useEffect(() => {
    localStorage.setItem("meetrec-theme", theme);
    const mq = window.matchMedia("(prefers-color-scheme: dark)");
    const apply = () => {
      const resolved = theme === "system" ? (mq.matches ? "dark" : "light") : theme;
      document.documentElement.setAttribute("data-theme", resolved);
    };
    apply();
    mq.addEventListener("change", apply);
    return () => mq.removeEventListener("change", apply);
  }, [theme]);

  const uiLang = resolveUiLang(settings?.ui_language);
  const tr = (key: I18nKey, vars?: Record<string, string | number>) => t(uiLang, key, vars);

  const refreshLibrary = async (includeDoneOverride?: boolean) => {
    const includeDone = includeDoneOverride ?? actionStatusFilter !== "open";
    const [m, a, s, mods, plat, sysHealth, rec, tpls, rts, secTxt, vocTxt, mcp, sched] =
      await Promise.all([
        api.listMeetings(),
        api.listAttention(includeDone),
        api.getSettings(),
        api.getModelsStatus(),
        api.getPlatformInfo(),
        api.getSystemHealth(),
        api.recordingStatus(),
        api.listTemplates(),
        api.listRoutines(),
        api.getSecretsText(),
        api.getVocabularyText(),
        api.getMcpConfig(),
        api.listUpcomingSchedule(),
      ]);
    setMeetings(m);
    setAttention(a);
    setSettings(s);
    setModels(mods);
    setPlatform(plat);
    setHealth(sysHealth);
    setRecStatus(rec);
    setTemplates(tpls);
    setRoutines(rts);
    setSecretsText(secTxt);
    setVocabularyText(vocTxt);
    setMcpConfig(mcp);
    setScheduleEvents(sched);
  };

  useEffect(() => {
    void refreshLibrary();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  useEffect(() => {
    void api
      .listAttention(actionStatusFilter !== "open")
      .then(setAttention)
      .catch(() => {});
  }, [actionStatusFilter]);

  useEffect(() => {
    if (!recStatus.recording) return;
    const timer = setInterval(async () => {
      try {
        setRecStatus(await api.recordingStatus());
      } catch {
        // ignore transient poll errors
      }
    }, 200);
    return () => clearInterval(timer);
  }, [recStatus.recording]);

  // Listen to live Tauri events for recording state changes and model download progress
  useEffect(() => {
    if (!isTauri()) return;
    let active = true;
    const unlisteners: UnlistenFn[] = [];

    const setup = async () => {
      const unlistenRec = await listen<RecordingChangedEvent>("recording-changed", async (event) => {
        if (!active) return;
        const payload = event.payload;
        if (payload.recording) {
          try {
            const status = await api.recordingStatus();
            if (!active) return;
            setRecStatus(
              status.recording
                ? status
                : {
                    recording: true,
                    session_id: payload.session_id,
                    elapsed_secs: 0,
                    mic_level: 0,
                    system_level: 0,
                    system_audio_active: false,
                    system_audio_note: null,
                  }
            );
          } catch {
            setRecStatus((prev) => ({
              ...prev,
              recording: true,
              session_id: payload.session_id,
            }));
          }
          if (!startingFromUiRef.current && payload.session_id) {
            noticeStartedRef.current(payload.session_id);
          }
        } else {
          setRecStatus({
            recording: false,
            session_id: null,
            elapsed_secs: 0,
            mic_level: 0,
            system_level: 0,
            system_audio_active: false,
            system_audio_note: null,
          });
          if (!stoppingFromUiRef.current && payload.session_id) {
            await finalizeStoppedRef.current(payload.session_id);
          }
        }
      });
      if (!active) {
        unlistenRec();
        return;
      }
      unlisteners.push(unlistenRec);

      const unlistenDownload = await listen<ModelDownloadProgressEvent>(
        "model-download-progress",
        (event) => {
          if (!active) return;
          setDownloadProgress(event.payload);
        }
      );
      if (!active) {
        unlistenDownload();
        return;
      }
      unlisteners.push(unlistenDownload);
    };

    void setup();
    return () => {
      active = false;
      for (const unlisten of unlisteners) {
        unlisten();
      }
    };
  }, []);

  // Poll for running meeting apps every 15s while not recording and detection is enabled
  useEffect(() => {
    if (!isTauri() || recStatus.recording || !settings || settings.detect_apps.length === 0) {
      setDetectedApps([]);
      return;
    }
    let cancelled = false;
    const poll = async () => {
      try {
        const found = await api.detectRunningMeetings();
        if (!cancelled) {
          setDetectedApps(found);
        }
      } catch {
        // ignore transient process scan errors
      }
    };
    void poll();
    const timer = setInterval(() => {
      void poll();
    }, 15_000);
    return () => {
      cancelled = true;
      clearInterval(timer);
    };
  }, [recStatus.recording, settings]);

  useEffect(() => {
    if (!searchQuery.trim()) {
      setSearchHits([]);
      return;
    }
    const handle = setTimeout(async () => {
      try {
        setSearchHits(await api.searchLibrary(searchQuery));
      } catch {
        setSearchHits([]);
      }
    }, 180);
    return () => clearTimeout(handle);
  }, [searchQuery]);

  const openMeeting = async (id: string, jumpToSeconds?: number) => {
    setSelectedId(id);
    setTab("meeting");
    try {
      const [d, files] = await Promise.all([
        api.getMeetingDetail(id),
        api.getMeetingAudioFiles(id),
      ]);
      setDetail(d);
      setAudioFiles(files);
      setAudioTrack(files.system_path ? "system" : "mic");
      if (jumpToSeconds !== undefined) {
        const hit = d.lines.find((l) => l.start >= jumpToSeconds) ?? d.lines[0];
        setActiveLineId(hit?.id ?? null);
        pendingSeekRef.current = jumpToSeconds;
      } else {
        setActiveLineId(null);
        pendingSeekRef.current = null;
      }
    } catch (e) {
      setNotice(String(e));
    }
  };

  const seekAudioTo = (secs: number, lineId?: number) => {
    if (lineId !== undefined) {
      setActiveLineId(lineId);
    } else if (detail) {
      const hit = detail.lines.find((l) => l.start >= secs) ?? detail.lines[0];
      setActiveLineId(hit?.id ?? null);
    }
    const el = audioRef.current;
    if (el) {
      el.currentTime = Math.max(0, secs);
      void el.play().catch(() => {
        // ignore autoplay rejections if media is not yet ready
      });
    } else {
      pendingSeekRef.current = Math.max(0, secs);
    }
  };

  const handleAsk = async (qOverride?: string) => {
    const q = (qOverride ?? question).trim();
    if (!q) return;
    setAsking(true);
    setAskResult(null);
    try {
      setAskResult(await api.askAi(q));
    } catch (e) {
      setAskResult({ ok: false, status: "failed", answer: "", sources: [], error: String(e) });
    } finally {
      setAsking(false);
    }
  };

  const handleDraft = async (item: ActionItemRow, rewrite = false) => {
    setDraftTarget(item);
    setDrafting(true);
    try {
      const res = await api.draftFollowup(item.meeting_id, item.id, rewrite ? draft?.message : undefined);
      setDraft(res);
    } catch (e) {
      setDraft({ ok: false, status: "failed", message: "", error: String(e) });
    } finally {
      setDrafting(false);
    }
  };

  const handleToggleDone = async (item: ActionItemRow) => {
    await api.toggleActionDone(item.meeting_id, item.id, !item.done);
    setAttention(await api.listAttention(actionStatusFilter !== "open"));
    if (detail && detail.row.id === item.meeting_id) {
      setDetail(await api.getMeetingDetail(item.meeting_id));
    }
  };

  const handleExport = async (fmt: "md" | "html") => {
    if (!detail) return;
    const text = await api.exportMeeting(detail.row.id, fmt);
    await navigator.clipboard.writeText(text);
    setNotice(`Copied ${fmt.toUpperCase()} export to clipboard`);
    setTimeout(() => setNotice(null), 2600);
  };

  const formatDuration = (secs: number) => {
    const mm = String(Math.floor(secs / 60)).padStart(2, "0");
    const ss = String(secs % 60).padStart(2, "0");
    return `${mm}:${ss}`;
  };

  const finalizeStoppedRecording = async (sessionId: string) => {
    const latestModels = await api.getModelsStatus();
    setModels(latestModels);
    const hasWhisper = latestModels.some((m) => m.group === "whisper" && m.installed);
    if (hasWhisper) {
      setTranscribing(true);
      setNotice(`Stopped recording (${sessionId}). Transcribing…`);
      try {
        await api.transcribeMeeting(sessionId);
        await refreshLibrary();
        await openMeeting(sessionId);
        setNotice(`Transcribed ${sessionId}`);
      } catch (e) {
        await refreshLibrary();
        setNotice(`Recording saved (${sessionId}), transcription failed: ${String(e)}`);
      } finally {
        setTranscribing(false);
      }
    } else {
      await refreshLibrary();
      setNotice(`Recording saved (${sessionId}). Download a Whisper model in Settings to transcribe.`);
    }
  };

  finalizeStoppedRef.current = finalizeStoppedRecording;
  noticeStartedRef.current = (sessionId: string) => {
    setNotice(`Recording started (${sessionId})`);
    setTimeout(() => setNotice(null), 2500);
  };

  const handleStartRecording = async (title?: string) => {
    if (recBusy || recStatus.recording || transcribing) return;
    setRecBusy(true);
    startingFromUiRef.current = true;
    try {
      const sessionId = await api.startRecording(title, "tim");
      const status = await api.recordingStatus();
      setRecStatus(
        status.recording
          ? status
          : {
              recording: true,
              session_id: sessionId,
              elapsed_secs: 0,
              mic_level: 0,
              system_level: 0,
              system_audio_active: false,
              system_audio_note: null,
            }
      );
      setNotice(`Recording started (${sessionId})`);
      setTimeout(() => setNotice(null), 2500);
    } catch (e) {
      setNotice(String(e));
    } finally {
      startingFromUiRef.current = false;
      setRecBusy(false);
    }
  };

  const handleToggleRecording = async () => {
    if (recBusy) return;
    if (!recStatus.recording) {
      await handleStartRecording();
      return;
    }
    setRecBusy(true);
    stoppingFromUiRef.current = true;
    try {
      const sessionId = await api.stopRecording();
      setRecStatus({
        recording: false,
        session_id: null,
        elapsed_secs: 0,
        mic_level: 0,
        system_level: 0,
        system_audio_active: false,
        system_audio_note: null,
      });
      await finalizeStoppedRecording(sessionId);
    } catch (e) {
      setNotice(String(e));
    } finally {
      stoppingFromUiRef.current = false;
      setRecBusy(false);
    }
  };

  const handleSummarize = async () => {
    if (!detail || summarizing) return;
    setSummarizing(true);
    try {
      const res = await api.summarizeMeeting(detail.row.id, selectedTemplateId || undefined);
      if (res.status === "ok") {
        setDetail(await api.getMeetingDetail(detail.row.id));
        await refreshLibrary();
        setNotice("Summary updated");
        setTimeout(() => setNotice(null), 2500);
      } else {
        setNotice(res.error ?? `Summary status: ${res.status}`);
      }
    } catch (e) {
      setNotice(String(e));
    } finally {
      setSummarizing(false);
    }
  };

  const handleRunRoutines = async () => {
    if (!detail) return;
    try {
      const report = await api.runRoutines(detail.row.id);
      if (report.errors.length > 0) {
        setNotice(report.errors.join("; "));
      } else if (report.exported.length > 0) {
        setNotice(`Exported ${report.exported.length} file(s) via routines`);
      } else if (report.matched_rules.length > 0) {
        setNotice(`Matched ${report.matched_rules.length} routine(s) (no export folder configured)`);
      } else {
        setNotice("No enabled routines matched this meeting");
      }
      setTimeout(() => setNotice(null), 3200);
    } catch (e) {
      setNotice(String(e));
    }
  };

  const startRenameSpeaker = (label: string, currentName: string, context: string) => {
    setEditingSpeaker({ label, context, value: currentName });
  };

  const commitRenameSpeaker = async () => {
    if (!detail || !editingSpeaker) return;
    const { label, value } = editingSpeaker;
    setEditingSpeaker(null);
    try {
      await api.renameSpeaker(detail.row.id, label, value);
      setDetail(await api.getMeetingDetail(detail.row.id));
      setNotice(`Updated speaker "${label}"`);
      setTimeout(() => setNotice(null), 2200);
    } catch (e) {
      setNotice(String(e));
    }
  };

  const handleSaveTemplate = async () => {
    if (!tplDraft) return;
    try {
      await api.saveTemplate(tplDraft);
      setTemplates(await api.listTemplates());
      setTplDraft(null);
      setNotice("Template saved");
      setTimeout(() => setNotice(null), 2200);
    } catch (e) {
      setNotice(String(e));
    }
  };

  const handleDeleteTemplate = async (id: string) => {
    try {
      await api.deleteTemplate(id);
      setTemplates(await api.listTemplates());
      if (selectedTemplateId === id) setSelectedTemplateId("");
      setNotice("Template deleted");
      setTimeout(() => setNotice(null), 2200);
    } catch (e) {
      setNotice(String(e));
    }
  };

  const handleSaveRoutine = async () => {
    if (!routineDraft) return;
    try {
      await api.saveRoutine(routineDraft);
      setRoutines(await api.listRoutines());
      setRoutineDraft(null);
      setNotice("Routine saved");
      setTimeout(() => setNotice(null), 2200);
    } catch (e) {
      setNotice(String(e));
    }
  };

  const handleToggleRoutine = async (rule: RoutineRule) => {
    try {
      await api.saveRoutine({ ...rule, enabled: !rule.enabled });
      setRoutines(await api.listRoutines());
    } catch (e) {
      setNotice(String(e));
    }
  };

  const handleDeleteRoutine = async (id: string) => {
    try {
      await api.deleteRoutine(id);
      setRoutines(await api.listRoutines());
      setNotice("Routine deleted");
      setTimeout(() => setNotice(null), 2200);
    } catch (e) {
      setNotice(String(e));
    }
  };

  const handleDownloadModel = async (modelId: string) => {
    if (downloadingModelId) return;
    setDownloadingModelId(modelId);
    setDownloadProgress({ model_id: modelId, downloaded: 0, total: 0, percent: 0 });
    try {
      const updated = await api.downloadModel(modelId);
      setModels(await api.getModelsStatus());
      setHealth(await api.getSystemHealth());
      setNotice(`Downloaded ${updated.name}`);
      setTimeout(() => setNotice(null), 3000);
    } catch (e) {
      setNotice(`Download failed: ${String(e)}`);
    } finally {
      setDownloadingModelId(null);
      setDownloadProgress(null);
    }
  };

  const activeDetectedApp = useMemo(
    () => detectedApps.find((a) => !dismissedApps.includes(a.display_name)) ?? null,
    [detectedApps, dismissedApps]
  );

  const handleImportWav = async () => {
    const path = importPath.trim();
    if (!path || importing) return;
    setImporting(true);
    try {
      const sessionId = await api.importWav(path, importTitle.trim() || undefined, "tim");
      setImportOpen(false);
      setImportPath("");
      setImportTitle("");
      const hasWhisper = models.some((m) => m.group === "whisper" && m.installed);
      if (importTranscribe && hasWhisper) {
        setTranscribing(true);
        setNotice(`Imported ${sessionId}. Transcribing…`);
        try {
          await api.transcribeMeeting(sessionId);
          await refreshLibrary();
          await openMeeting(sessionId);
          setNotice(`Imported and transcribed ${sessionId}`);
        } catch (e) {
          await refreshLibrary();
          setNotice(`Imported WAV (${sessionId}), transcription failed: ${String(e)}`);
        } finally {
          setTranscribing(false);
        }
      } else {
        await refreshLibrary();
        setNotice(
          hasWhisper
            ? `Imported WAV (${sessionId}).`
            : `Imported WAV (${sessionId}). Download a Whisper model in Settings to transcribe.`
        );
      }
    } catch (e) {
      setNotice(`Import failed: ${String(e)}`);
    } finally {
      setImporting(false);
    }
  };

  const groupedMeetings = useMemo(() => {
    const today = new Date().toISOString().slice(0, 10);
    const yesterday = new Date(Date.now() - 86400_000).toISOString().slice(0, 10);
    const groups: { label: string; items: MeetingRow[] }[] = [
      { label: tr("group.today"), items: [] },
      { label: tr("group.yesterday"), items: [] },
      { label: tr("group.earlier"), items: [] },
    ];
    for (const m of meetings) {
      const d = m.date.slice(0, 10);
      if (d === today) groups[0].items.push(m);
      else if (d === yesterday) groups[1].items.push(m);
      else groups[2].items.push(m);
    }
    return groups.filter((g) => g.items.length > 0);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [meetings, uiLang]);

  const openAttentionCount = useMemo(
    () => attention.filter((a) => !a.done).length,
    [attention]
  );

  const ownerOptions = useMemo(() => {
    const set = new Set<string>();
    let hasUnassigned = false;
    for (const item of attention) {
      const owner = item.owner?.trim();
      if (owner) set.add(owner);
      else hasUnassigned = true;
    }
    return {
      owners: Array.from(set).sort((a, b) => a.localeCompare(b)),
      hasUnassigned,
    };
  }, [attention]);

  const filteredAttention = useMemo(() => {
    const q = actionSearch.trim().toLowerCase();
    return attention.filter((item) => {
      if (actionStatusFilter === "open" && item.done) return false;
      if (actionStatusFilter === "done" && !item.done) return false;
      if (actionOwnerFilter === "__unassigned__") {
        if (item.owner && item.owner.trim() !== "") return false;
      } else if (actionOwnerFilter) {
        if ((item.owner ?? "").trim() !== actionOwnerFilter) return false;
      }
      if (q) {
        const hay = `${item.title} ${item.description} ${item.meeting} ${item.owner ?? ""} ${item.quote}`.toLowerCase();
        if (!hay.includes(q)) return false;
      }
      return true;
    });
  }, [attention, actionStatusFilter, actionOwnerFilter, actionSearch]);

  const attentionByLevel = useMemo(
    () =>
      levelTab === "all"
        ? filteredAttention
        : filteredAttention.filter((a) => a.level === levelTab),
    [filteredAttention, levelTab]
  );

  const speakerLanes = useMemo(() => {
    if (!detail || detail.lines.length === 0) {
      return { totalDuration: 0, speakers: [], blocks: [] };
    }
    const labelOrder: string[] = [];
    for (const lbl of detail.labels) {
      if (!labelOrder.includes(lbl)) labelOrder.push(lbl);
    }
    for (const line of detail.lines) {
      if (!labelOrder.includes(line.label)) labelOrder.push(line.label);
    }

    const colorMap = new Map<string, string>();
    labelOrder.forEach((lbl, idx) => {
      colorMap.set(lbl, SPEAKER_COLORS[idx % SPEAKER_COLORS.length]);
    });

    const statsMap = new Map<
      string,
      { label: string; name: string; color: string; secs: number; segments: number }
    >();
    let maxEnd = 1;
    for (const line of detail.lines) {
      const dur = Math.max(0, line.end - line.start);
      maxEnd = Math.max(maxEnd, line.end, line.start + 0.5);
      const existing = statsMap.get(line.label);
      if (existing) {
        existing.secs += dur;
        existing.segments += 1;
        existing.name = line.speaker;
      } else {
        statsMap.set(line.label, {
          label: line.label,
          name: line.speaker,
          color: colorMap.get(line.label) ?? SPEAKER_COLORS[0],
          secs: dur,
          segments: 1,
        });
      }
    }

    const totalTalkSecs = Array.from(statsMap.values()).reduce((sum, s) => sum + s.secs, 0);
    const totalSegments = detail.lines.length;
    const speakers = Array.from(statsMap.values())
      .map((s) => ({
        ...s,
        pct:
          totalTalkSecs > 0
            ? Math.round((s.secs / totalTalkSecs) * 100)
            : Math.round((s.segments / totalSegments) * 100),
      }))
      .sort((a, b) => b.secs - a.secs || b.segments - a.segments);

    const blocks = detail.lines.map((line) => {
      const start = Math.max(0, line.start);
      const end = Math.max(line.end, start + 0.25);
      const leftPct = Math.min(99.4, (start / maxEnd) * 100);
      const rawWidth = ((end - start) / maxEnd) * 100;
      const widthPct = Math.min(100 - leftPct, Math.max(0.6, rawWidth));
      return {
        line,
        leftPct,
        widthPct,
        color: colorMap.get(line.label) ?? SPEAKER_COLORS[0],
      };
    });

    return { totalDuration: maxEnd, speakers, blocks };
  }, [detail]);

  const saveSettingsObj = async (next: Settings, toast?: string) => {
    try {
      const saved = await api.updateSettings(next);
      setSettings(saved);
      const [h, sched] = await Promise.all([
        api.getSystemHealth(),
        api.listUpcomingSchedule(),
      ]);
      setHealth(h);
      setScheduleEvents(sched);
      setNotice(toast ?? "Settings saved");
      setTimeout(() => setNotice(null), 2200);
    } catch (e) {
      setNotice(String(e));
    }
  };

  const handleCompleteOnboarding = async () => {
    if (!settings) return;
    setOnboardingDismissed(true);
    await saveSettingsObj({ ...settings, detect_confirmed: true });
  };

  const handleSaveSecrets = async () => {
    if (savingSecrets) return;
    setSavingSecrets(true);
    try {
      await api.saveSecretsText(secretsText);
      setNotice("Saved secrets.txt");
      setTimeout(() => setNotice(null), 2200);
    } catch (e) {
      setNotice(String(e));
    } finally {
      setSavingSecrets(false);
    }
  };

  const handleSaveVocabulary = async () => {
    if (savingVocab) return;
    setSavingVocab(true);
    try {
      await api.saveVocabularyText(vocabularyText);
      setNotice("Saved vocabulary.txt");
      setTimeout(() => setNotice(null), 2200);
    } catch (e) {
      setNotice(String(e));
    } finally {
      setSavingVocab(false);
    }
  };

  const handleCopyMcpJson = async () => {
    if (!mcpConfig) return;
    await navigator.clipboard.writeText(JSON.stringify(mcpConfig, null, 2));
    setNotice(tr("mcp.copied"));
    setTimeout(() => setNotice(null), 2400);
  };

  const toggleDetectApp = (appName: string) => {
    if (!settings) return;
    const exists = settings.detect_apps.includes(appName);
    const detect_apps = exists
      ? settings.detect_apps.filter((a) => a !== appName)
      : [...settings.detect_apps, appName];
    setSettings({ ...settings, detect_apps });
  };

  const orbState: OrbState = recStatus.recording
    ? "listening"
    : asking || drafting || summarizing || transcribing
      ? "thinking"
      : "idle";

  const levelPct = (v: number) => Math.min(100, Math.round(Math.sqrt(Math.max(0, v)) * 100));

  const activeAudioPath =
    audioTrack === "system"
      ? audioFiles.system_path ?? audioFiles.mic_path
      : audioFiles.mic_path ?? audioFiles.system_path;
  const activeAudioSrc = activeAudioPath ? toAssetUrl(activeAudioPath) : null;

  return (
    <div className="shell">
      {/* Sidebar */}
      <aside className="glass-panel">
        <div className="sidebar-top">
          <div className="brand">
            <div className="brand-dots">
              <span /><span /><span /><span />
            </div>
            MeetRecorder
          </div>
          <div className="theme-pills" role="group" aria-label="Theme">
            {(["system", "light", "dark"] as ThemeMode[]).map((m) => (
              <button
                key={m}
                className={theme === m ? "active" : ""}
                onClick={() => setTheme(m)}
                title={`Theme: ${m}`}
              >
                {m === "system" ? <Monitor size={13} /> : m === "light" ? <Sun size={13} /> : <Moon size={13} />}
              </button>
            ))}
          </div>
        </div>

        <div className="sidebar-body">
          <nav className="icon-rail">
            <button className={`rail-btn ${tab === "home" ? "active" : ""}`} onClick={() => setTab("home")} title={tr("nav.home")}>
              <Sparkles size={17} />
            </button>
            <button className={`rail-btn ${tab === "attention" ? "active" : ""}`} onClick={() => setTab("attention")} title={tr("nav.attention")}>
              <Lightbulb size={17} />
              {openAttentionCount > 0 && <span className="rail-badge">{openAttentionCount}</span>}
            </button>
            <button
              className={`rail-btn ${tab === "meeting" ? "active" : ""}`}
              onClick={() => {
                if (selectedId) setTab("meeting");
                else if (meetings[0]) void openMeeting(meetings[0].id);
              }}
              title={tr("nav.meeting")}
            >
              <FileText size={17} />
            </button>
            <div style={{ flex: 1 }} />
            <button className={`rail-btn ${tab === "settings" ? "active" : ""}`} onClick={() => setTab("settings")} title={tr("nav.settings")}>
              <SettingsIcon size={17} />
            </button>
          </nav>

          <div className="history-col">
            <button
              className={`btn ${recStatus.recording ? "" : "btn-primary"}`}
              style={{
                justifyContent: "center",
                borderColor: recStatus.recording ? "var(--danger)" : undefined,
                color: recStatus.recording ? "var(--danger)" : undefined,
              }}
              title={recStatus.recording ? tr("action.stop_tooltip") : tr("action.record_tooltip")}
              disabled={recBusy || transcribing}
              onClick={() => void handleToggleRecording()}
            >
              {recStatus.recording ? (
                <>
                  <Square size={13} /> {tr("action.stop")} · {formatDuration(recStatus.elapsed_secs)}
                </>
              ) : transcribing ? (
                tr("action.transcribing")
              ) : (
                <>
                  <Mic size={13} /> {tr("action.record")}
                </>
              )}
            </button>

            <button
              className="btn"
              style={{ justifyContent: "center" }}
              disabled={importing || transcribing}
              onClick={() => setImportOpen(true)}
            >
              <Upload size={13} /> {tr("action.import_wav")}
            </button>

            {recStatus.recording && (
              <div className="glass-card" style={{ padding: "8px 10px", display: "flex", flexDirection: "column", gap: 6 }}>
                <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", fontSize: 11 }}>
                  <span className="pill" title={recStatus.system_audio_note ?? undefined}>
                    {recStatus.system_audio_active ? tr("rec.dual_stream") : tr("rec.mic_only")}
                  </span>
                  <span style={{ color: "var(--text-2)" }}>{formatDuration(recStatus.elapsed_secs)}</span>
                </div>
                <div className="level-row" style={{ gridTemplateColumns: "34px 1fr 28px" }}>
                  <span>{tr("rec.mic")}</span>
                  <div className="level-track">
                    <div className="level-fill" style={{ width: `${levelPct(recStatus.mic_level)}%` }} />
                  </div>
                  <span>{levelPct(recStatus.mic_level)}%</span>
                </div>
                <div className="level-row" style={{ gridTemplateColumns: "34px 1fr 28px" }}>
                  <span>{tr("rec.sys")}</span>
                  <div className="level-track">
                    <div className="level-fill system" style={{ width: `${levelPct(recStatus.system_level)}%` }} />
                  </div>
                  <span>{recStatus.system_audio_active ? `${levelPct(recStatus.system_level)}%` : "—"}</span>
                </div>
              </div>
            )}

            <div className="search-box">
              <Search size={13} color="var(--text-2)" />
              <input
                placeholder={tr("search.placeholder")}
                value={searchQuery}
                onChange={(e) => setSearchQuery(e.target.value)}
              />
            </div>

            <div className="history-list">
              {searchQuery.trim() ? (
                searchHits.length === 0 ? (
                  <div style={{ fontSize: 12, color: "var(--text-2)", padding: 8 }}>{tr("search.no_matches")}</div>
                ) : (
                  searchHits.map((h, i) => (
                    <button key={i} className="meeting-row" onClick={() => void openMeeting(h.meeting_id)}>
                      <span className="meeting-row-title">{h.title}</span>
                      <span className="meeting-row-meta">
                        [{h.where}] {h.text.slice(0, 64)}
                      </span>
                    </button>
                  ))
                )
              ) : groupedMeetings.length === 0 ? (
                <div style={{ fontSize: 12, color: "var(--text-2)", padding: 8 }}>
                  {tr("meetings.empty")}
                </div>
              ) : (
                groupedMeetings.map((g) => (
                  <div key={g.label}>
                    <div className="group-label">{g.label}</div>
                    {g.items.map((m) => (
                      <button
                        key={m.id}
                        className={`meeting-row ${tab === "meeting" && selectedId === m.id ? "active" : ""}`}
                        onClick={() => void openMeeting(m.id)}
                      >
                        <span className="meeting-row-title">{m.title}</span>
                        <span className="meeting-row-meta">
                          {m.date.slice(11, 16)} · {m.duration_min ?? "-"}m · {m.app}
                        </span>
                      </button>
                    ))}
                  </div>
                ))
              )}
            </div>
          </div>
        </div>
      </aside>

      {/* Main Content */}
      <main className="glass-panel">
        <div className="main-scroll">
          {!recStatus.recording && activeDetectedApp && (
            <div className="glass-card detect-banner no-print">
              <div className="detect-banner-info">
                <span className="detect-dot" aria-hidden="true" />
                <span>{tr("detect.banner", { app: activeDetectedApp.display_name })}</span>
              </div>
              <div className="detect-banner-actions">
                <button
                  className="btn btn-primary"
                  disabled={recBusy || transcribing}
                  onClick={() => void handleStartRecording(activeDetectedApp.display_name)}
                >
                  <Mic size={13} /> {tr("action.record")}
                </button>
                <button
                  className="btn"
                  onClick={() =>
                    setDismissedApps((prev) =>
                      prev.includes(activeDetectedApp.display_name)
                        ? prev
                        : [...prev, activeDetectedApp.display_name]
                    )
                  }
                >
                  <X size={13} /> {tr("detect.dismiss")}
                </button>
              </div>
            </div>
          )}

          {notice && (
            <div className="glass-card no-print" style={{ marginBottom: 14, borderColor: "var(--ok)", fontSize: 12.5 }}>
              {notice}
            </div>
          )}

          {tab === "home" && (
            <div style={{ maxWidth: 740, margin: "0 auto", display: "flex", flexDirection: "column", gap: 20 }}>
              <div style={{ display: "flex", flexDirection: "column", alignItems: "center", gap: 12, paddingTop: 12 }}>
                <AiOrb state={orbState} size={82} level={recStatus.recording ? recStatus.mic_level : 0} />
                <h1 style={{ margin: 0, fontSize: 24, fontWeight: 700 }}>
                  {tr("home.welcome")}{settings?.user_name ? `, ${settings.user_name}` : ""}
                </h1>
                <p style={{ margin: 0, fontSize: 13.5, color: "var(--text-2)" }}>
                  {tr("home.stats", {
                    meetings: meetings.length,
                    actions: openAttentionCount,
                    backend: platform ? `${platform.backend_name} (${platform.os})` : "Pure Rust core",
                  })}
                </p>
                {recStatus.recording && (
                  <div className="glass-card level-meter-card">
                    <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8 }}>
                      <strong style={{ fontSize: 12.5 }}>{tr("rec.live_capture")}</strong>
                      <span
                        className={`pill ${recStatus.system_audio_active ? "" : "pill-medium"}`}
                        title={recStatus.system_audio_note ?? undefined}
                      >
                        {recStatus.system_audio_active ? tr("rec.sys_active") : tr("rec.sys_unavailable")}
                      </span>
                    </div>
                    <div className="level-row">
                      <span>{tr("rec.mic")}</span>
                      <div className="level-track">
                        <div className="level-fill" style={{ width: `${levelPct(recStatus.mic_level)}%` }} />
                      </div>
                      <span>{levelPct(recStatus.mic_level)}%</span>
                    </div>
                    <div className="level-row">
                      <span>{tr("rec.system")}</span>
                      <div className="level-track">
                        <div className="level-fill system" style={{ width: `${levelPct(recStatus.system_level)}%` }} />
                      </div>
                      <span>{recStatus.system_audio_active ? `${levelPct(recStatus.system_level)}%` : tr("rec.off")}</span>
                    </div>
                    {recStatus.system_audio_note && (
                      <span style={{ fontSize: 11, color: "var(--text-2)" }}>{recStatus.system_audio_note}</span>
                    )}
                  </div>
                )}
                <div style={{ display: "flex", flexWrap: "wrap", gap: 8, justifyContent: "center" }}>
                  <button
                    className={`btn ${recStatus.recording ? "" : "btn-primary"}`}
                    style={{
                      borderColor: recStatus.recording ? "var(--danger)" : undefined,
                      color: recStatus.recording ? "var(--danger)" : undefined,
                    }}
                    title={recStatus.recording ? tr("action.stop_tooltip") : tr("action.record_tooltip")}
                    disabled={recBusy || transcribing}
                    onClick={() => void handleToggleRecording()}
                  >
                    {recStatus.recording ? (
                      <>
                        <Square size={14} /> {tr("action.stop_recording")} ({formatDuration(recStatus.elapsed_secs)})
                      </>
                    ) : transcribing ? (
                      tr("action.transcribing")
                    ) : (
                      <>
                        <Mic size={14} /> {tr("action.start_recording")}
                      </>
                    )}
                  </button>
                  <button className="btn" onClick={() => setTab("attention")}>
                    <Lightbulb size={14} /> {tr("home.needs_attention", { count: openAttentionCount })}
                  </button>
                  <button className="btn" onClick={() => void handleAsk(tr("home.prompt_summarize_week"))}>
                    {tr("home.summarize_week")}
                  </button>
                  <button className="btn" onClick={() => void handleAsk(tr("home.prompt_find_commitments"))}>
                    {tr("home.find_commitments")}
                  </button>
                </div>
                <div className="hotkey-hint">{tr("action.hotkey_hint")}</div>
              </div>

              {settings &&
                health &&
                !onboardingDismissed &&
                (health.installed_whisper_models === 0 || !settings.detect_confirmed) && (
                  <div className="glass-card onboarding-card">
                    <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 10, flexWrap: "wrap" }}>
                      <div>
                        <strong style={{ fontSize: 14.5 }}>{tr("onboarding.title")}</strong>
                        <div style={{ fontSize: 12, color: "var(--text-2)" }}>{tr("onboarding.subtitle")}</div>
                      </div>
                      <button className="btn btn-primary" onClick={() => void handleCompleteOnboarding()}>
                        <CheckCircle2 size={13} /> {tr("onboarding.dismiss")}
                      </button>
                    </div>
                    <div className="onboarding-steps">
                      <div className="onboarding-step">
                        <div>
                          <div style={{ fontWeight: 600 }}>{tr("onboarding.step1_title")}</div>
                          <div style={{ fontSize: 11.5, color: "var(--text-2)", marginTop: 4 }}>
                            {tr("onboarding.step1_desc", { count: health.installed_whisper_models })}
                          </div>
                        </div>
                        {health.installed_whisper_models > 0 ? (
                          <span className="pill" style={{ width: "fit-content" }}>
                            <Check size={11} /> {tr("onboarding.step1_done")}
                          </span>
                        ) : (
                          <button
                            className="btn"
                            disabled={downloadingModelId !== null}
                            onClick={() => void handleDownloadModel("ggml-base")}
                          >
                            <Download size={12} />{" "}
                            {downloadingModelId === "ggml-base"
                              ? tr("onboarding.downloading")
                              : tr("onboarding.download_base")}
                          </button>
                        )}
                      </div>
                      <div className="onboarding-step">
                        <div>
                          <div style={{ fontWeight: 600 }}>{tr("onboarding.step2_title")}</div>
                          <div style={{ fontSize: 11.5, color: "var(--text-2)", marginTop: 4 }}>
                            {tr("onboarding.step2_desc", {
                              engine: settings.summary_engine,
                              model: settings.openai_model,
                            })}
                          </div>
                        </div>
                        <div style={{ display: "flex", gap: 6, flexWrap: "wrap" }}>
                          <button
                            className="btn"
                            onClick={async () => {
                              const res = await api.probeEngine();
                              setProbeMsg(`${res.state}: ${res.detail}`);
                              setNotice(`${res.state}: ${res.detail}`);
                              setTimeout(() => setNotice(null), 3000);
                            }}
                          >
                            {tr("onboarding.test_connection")}
                          </button>
                          <button
                            className="btn"
                            onClick={() => {
                              setTab("settings");
                              setSettingsTab("general");
                            }}
                          >
                            {tr("onboarding.open_settings")}
                          </button>
                        </div>
                      </div>
                      <div className="onboarding-step">
                        <div>
                          <div style={{ fontWeight: 600 }}>{tr("onboarding.step3_title")}</div>
                          <div style={{ fontSize: 11.5, color: "var(--text-2)", marginTop: 4 }}>
                            {tr("onboarding.step3_desc", { count: settings.detect_apps.length })}
                          </div>
                        </div>
                        <button
                          className="btn"
                          onClick={() => {
                            setTab("settings");
                            setSettingsTab("general");
                          }}
                        >
                          {tr("onboarding.open_settings")}
                        </button>
                      </div>
                    </div>
                  </div>
                )}

              {settings?.calendar_ics_path?.trim() && scheduleEvents.length > 0 && (
                <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                  <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8 }}>
                    <span style={{ display: "inline-flex", alignItems: "center", gap: 6, fontWeight: 700, fontSize: 13.5 }}>
                      <Calendar size={15} color="var(--accent)" /> {tr("schedule.title")}
                    </span>
                    <span style={{ fontSize: 11.5, color: "var(--text-2)" }}>{tr("schedule.subtitle")}</span>
                  </div>
                  {scheduleEvents.map((ev) => (
                    <div key={ev.uid} className="schedule-row">
                      <div style={{ display: "flex", flexDirection: "column", gap: 3, minWidth: 0, flex: 1 }}>
                        <strong style={{ fontSize: 13 }}>{ev.title}</strong>
                        <span style={{ fontSize: 11.5, color: "var(--text-2)" }}>
                          {ev.start_display}
                          {ev.location ? ` · ${ev.location}` : ""}
                        </span>
                        {ev.attendees.length > 0 && (
                          <span style={{ fontSize: 11, color: "var(--text-2)" }}>
                            {tr("schedule.attendees", { list: ev.attendees.slice(0, 4).join(", ") })}
                          </span>
                        )}
                      </div>
                      <button
                        className="btn btn-primary"
                        disabled={recBusy || recStatus.recording || transcribing}
                        onClick={() => void handleStartRecording(ev.title)}
                      >
                        <Mic size={12} /> {tr("schedule.record_with_title")}
                      </button>
                    </div>
                  ))}
                </div>
              )}

              <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                <textarea
                  rows={2}
                  className="input-field"
                  placeholder={tr("home.ask_placeholder")}
                  value={question}
                  onChange={(e) => setQuestion(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === "Enter" && !e.shiftKey) {
                      e.preventDefault();
                      void handleAsk();
                    }
                  }}
                />
                <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
                  <span style={{ fontSize: 11.5, color: "var(--text-2)" }}>
                    {tr("home.engine_meta", {
                      engine: settings?.summary_engine ?? "openai_compat",
                      model: settings?.openai_model ?? "llama3.1",
                    })}
                  </span>
                  <button className="btn btn-primary" disabled={asking} onClick={() => void handleAsk()}>
                    <Send size={13} /> {asking ? tr("home.thinking") : tr("home.ask")}
                  </button>
                </div>
                {askResult && (
                  <div style={{ borderTop: "1px solid var(--glass-border)", paddingTop: 10, fontSize: 13.5, lineHeight: 1.55 }}>
                    {askResult.ok ? (
                      <>
                        <p style={{ margin: "0 0 8px" }}>{askResult.answer}</p>
                        {askResult.sources.length > 0 && (
                          <div style={{ display: "flex", flexWrap: "wrap", gap: 6 }}>
                            {askResult.sources.map((s) => (
                              <button key={s.meeting_id} className="btn" onClick={() => void openMeeting(s.meeting_id)}>
                                <FileText size={12} /> {s.note || s.meeting_id}
                              </button>
                            ))}
                          </div>
                        )}
                      </>
                    ) : (
                      <span style={{ color: "var(--danger)" }}>{askResult.error}</span>
                    )}
                  </div>
                )}
              </div>
            </div>
          )}

          {tab === "attention" && (
            <div style={{ display: "grid", gridTemplateColumns: draftTarget ? "1fr 340px" : "1fr", gap: 16 }}>
              <div style={{ display: "flex", flexDirection: "column", gap: 14 }}>
                <div style={{ display: "flex", alignItems: "center", gap: 12 }}>
                  <AiOrb state={drafting ? "thinking" : "idle"} size={38} />
                  <div>
                    <h2 style={{ margin: 0, fontSize: 20 }}>{tr("attention.title")}</h2>
                    <span style={{ fontSize: 12.5, color: "var(--text-2)" }}>
                      {tr("attention.subtitle")}
                    </span>
                  </div>
                </div>
                <div className="filter-bar">
                  <div className="subtab-bar">
                    {(
                      [
                        ["open", tr("attention.status_open")],
                        ["done", tr("attention.status_done")],
                        ["all", tr("attention.status_all")],
                      ] as ["open" | "done" | "all", string][]
                    ).map(([statusKey, label]) => (
                      <button
                        key={statusKey}
                        className={`btn ${actionStatusFilter === statusKey ? "btn-primary" : ""}`}
                        onClick={() => setActionStatusFilter(statusKey)}
                      >
                        {label}
                      </button>
                    ))}
                  </div>
                  <select
                    className="input-field"
                    style={{ width: "auto", minWidth: 150 }}
                    aria-label={tr("attention.all_owners")}
                    value={actionOwnerFilter}
                    onChange={(e) => setActionOwnerFilter(e.target.value)}
                  >
                    <option value="">{tr("attention.all_owners")}</option>
                    {ownerOptions.owners.map((owner) => (
                      <option key={owner} value={owner}>
                        {owner}
                      </option>
                    ))}
                    {ownerOptions.hasUnassigned && (
                      <option value="__unassigned__">{tr("attention.unassigned")}</option>
                    )}
                  </select>
                  <div className="search-box" style={{ flex: 1, minWidth: 190 }}>
                    <Search size={13} color="var(--text-2)" />
                    <input
                      placeholder={tr("attention.search_placeholder")}
                      value={actionSearch}
                      onChange={(e) => setActionSearch(e.target.value)}
                    />
                  </div>
                </div>
                <div style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
                  {(["all", "high", "medium", "low"] as const).map((lvl) => (
                    <button
                      key={lvl}
                      className={`btn ${levelTab === lvl ? "btn-primary" : ""}`}
                      onClick={() => setLevelTab(lvl)}
                    >
                      {lvl === "all" ? tr("attention.priority_all") : lvl.toUpperCase()} (
                      {lvl === "all"
                        ? filteredAttention.length
                        : filteredAttention.filter((a) => a.level === lvl).length}
                      )
                    </button>
                  ))}
                </div>
                {attentionByLevel.length === 0 ? (
                  <div className="glass-card" style={{ color: "var(--text-2)", fontSize: 13 }}>
                    {tr("attention.empty")}
                  </div>
                ) : (
                  attentionByLevel.map((item) => (
                    <div
                      key={`${item.meeting_id}-${item.id}`}
                      className={`glass-card ${item.done ? "item-done" : ""}`}
                      style={{ display: "flex", flexDirection: "column", gap: 8 }}
                    >
                      <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8 }}>
                        <strong style={{ textDecoration: item.done ? "line-through" : undefined }}>
                          {item.title}
                        </strong>
                        <div style={{ display: "flex", gap: 6, alignItems: "center" }}>
                          {item.done && <span className="pill pill-low">{tr("attention.done_badge")}</span>}
                          <span className={`pill pill-${item.level}`}>{item.level}</span>
                        </div>
                      </div>
                      <div style={{ fontSize: 12, color: "var(--text-2)" }}>
                        {item.owner ?? tr("attention.unassigned")} · {item.meeting} ({item.date}){" "}
                        {item.due ? `· ${tr("attention.due", { date: item.due })}` : ""}
                      </div>
                      <div style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
                        <button className="btn btn-primary" onClick={() => void handleDraft(item)}>
                          {tr("attention.draft_followup")}
                        </button>
                        <button className="btn" onClick={() => void handleToggleDone(item)}>
                          <Check size={13} /> {item.done ? tr("attention.reopen") : tr("attention.mark_done")}
                        </button>
                        <button className="btn" onClick={() => void openMeeting(item.meeting_id)}>
                          {tr("attention.open_meeting")}
                        </button>
                      </div>
                    </div>
                  ))
                )}
              </div>

              {draftTarget && (
                <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10, height: "fit-content" }}>
                  <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
                    <strong>{tr("attention.draft_title")}</strong>
                    <button className="btn" onClick={() => { setDraftTarget(null); setDraft(null); }}>{tr("attention.close")}</button>
                  </div>
                  <span style={{ fontSize: 12, color: "var(--text-2)" }}>
                    {tr("attention.for", {
                      owner: draftTarget.owner ?? tr("attention.teammate"),
                      title: draftTarget.title,
                    })}
                  </span>
                  <textarea
                    rows={5}
                    className="input-field"
                    value={drafting ? tr("attention.drafting") : draft?.ok ? draft.message : draft?.error ?? ""}
                    readOnly
                  />
                  <div style={{ display: "flex", gap: 8 }}>
                    <button
                      className="btn btn-primary"
                      disabled={!draft?.ok}
                      onClick={async () => {
                        if (draft?.message) {
                          await navigator.clipboard.writeText(draft.message);
                          setNotice("Follow-up draft copied (never sent automatically)");
                          setTimeout(() => setNotice(null), 2500);
                        }
                      }}
                    >
                      <Copy size={13} /> {tr("attention.copy")}
                    </button>
                    <button className="btn" disabled={drafting} onClick={() => void handleDraft(draftTarget, true)}>
                      <RefreshCw size={13} /> {tr("attention.rewrite")}
                    </button>
                  </div>
                  <span style={{ fontSize: 11, color: "var(--text-2)" }}>
                    {tr("attention.draft_note")}
                  </span>
                </div>
              )}
            </div>
          )}

          {tab === "meeting" && detail && (
            <div style={{ display: "flex", flexDirection: "column", gap: 16 }}>
              <div style={{ display: "flex", justifyContent: "space-between", alignItems: "flex-start", gap: 12, flexWrap: "wrap" }}>
                <div>
                  <h2 style={{ margin: 0, fontSize: 22 }}>{detail.row.title}</h2>
                  <span style={{ fontSize: 12.5, color: "var(--text-2)" }}>
                    {detail.row.date} · {detail.row.duration_min ?? "-"} min · {detail.row.app}
                    {detail.attendees.length > 0 ? ` · ${tr("meeting.attendees", { list: detail.attendees.join(", ") })}` : ""}
                  </span>
                </div>
                <div className="no-print" style={{ display: "flex", gap: 8, flexWrap: "wrap", alignItems: "center" }}>
                  <select
                    className="input-field template-select"
                    aria-label="Summary template"
                    value={selectedTemplateId}
                    onChange={(e) => setSelectedTemplateId(e.target.value)}
                    disabled={summarizing}
                  >
                    <option value="">{tr("meeting.template_auto")}</option>
                    {templates.map((tpl) => (
                      <option key={tpl.id} value={tpl.id}>
                        {tpl.name}{tpl.builtin ? "" : " (Custom)"}
                      </option>
                    ))}
                  </select>
                  <button
                    className="btn btn-primary"
                    disabled={summarizing}
                    onClick={() => void handleSummarize()}
                  >
                    <Sparkles size={13} />{" "}
                    {summarizing
                      ? tr("meeting.summarizing")
                      : detail.summary?.status === "ok"
                        ? tr("meeting.resummarize")
                        : tr("meeting.summarize")}
                  </button>
                  {routines.some((r) => r.enabled) && (
                    <button
                      className="btn"
                      title="Run matching post-meeting routines for this meeting"
                      onClick={() => void handleRunRoutines()}
                    >
                      <FolderOutput size={13} /> {tr("meeting.run_routines")}
                    </button>
                  )}
                  <button className="btn" onClick={() => void handleExport("md")}>
                    <Download size={13} /> {tr("meeting.copy_md")}
                  </button>
                  <button className="btn" onClick={() => void handleExport("html")}>
                    {tr("meeting.copy_html")}
                  </button>
                  <button className="btn" onClick={() => window.print()} title="Print or Save as PDF">
                    <Printer size={13} /> {tr("meeting.print_pdf")}
                  </button>
                </div>
              </div>

              {speakerLanes.speakers.length > 0 && (
                <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                  <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
                    <span style={{ display: "inline-flex", alignItems: "center", gap: 6, fontSize: 13, fontWeight: 600 }}>
                      <Users size={15} color="var(--accent)" /> {tr("meeting.speaker_lanes")}
                    </span>
                    <span className="no-print" style={{ fontSize: 11.5, color: "var(--text-2)" }}>
                      {tr("meeting.speaker_lanes_hint")}
                    </span>
                  </div>
                  <div className="speaker-lanes-track" role="region" aria-label="Speaker timeline">
                    {speakerLanes.blocks.map(({ line, leftPct, widthPct, color }) => (
                      <button
                        key={line.id}
                        type="button"
                        className={`speaker-lane-block ${activeLineId === line.id ? "active" : ""} ${line.off_record ? "off-record" : ""}`}
                        style={{
                          left: `${leftPct}%`,
                          width: `${widthPct}%`,
                          backgroundColor: color,
                        }}
                        title={`${line.speaker} (${line.at}): ${line.text.slice(0, 80)}`}
                        onClick={() => seekAudioTo(line.start, line.id)}
                      />
                    ))}
                  </div>
                  <div className="speaker-lanes-axis">
                    <span>00:00:00</span>
                    <span>{formatHms(speakerLanes.totalDuration)}</span>
                  </div>
                  <div className="speaker-chips">
                    {speakerLanes.speakers.map((sp) => {
                      const isEditing =
                        editingSpeaker?.label === sp.label && editingSpeaker?.context === "lane";
                      if (isEditing) {
                        return (
                          <form
                            key={sp.label}
                            className="inline-rename-form no-print"
                            onSubmit={(e) => {
                              e.preventDefault();
                              void commitRenameSpeaker();
                            }}
                          >
                            <span className="speaker-dot" style={{ backgroundColor: sp.color }} />
                            <input
                              className="inline-rename-input"
                              value={editingSpeaker.value}
                              onChange={(e) =>
                                setEditingSpeaker({ ...editingSpeaker, value: e.target.value })
                              }
                              onKeyDown={(e) => {
                                if (e.key === "Escape") setEditingSpeaker(null);
                              }}
                              placeholder={sp.label}
                              autoFocus
                            />
                            <button type="submit" className="btn" style={{ padding: "3px 7px", fontSize: 11 }}>
                              <Check size={11} />
                            </button>
                            <button
                              type="button"
                              className="btn"
                              style={{ padding: "3px 7px", fontSize: 11 }}
                              onClick={() => setEditingSpeaker(null)}
                            >
                              <X size={11} />
                            </button>
                          </form>
                        );
                      }
                      return (
                        <button
                          key={sp.label}
                          type="button"
                          className="speaker-chip"
                          title={`Rename ${sp.name} (${sp.label})`}
                          onClick={() => startRenameSpeaker(sp.label, sp.name, "lane")}
                        >
                          <span className="speaker-dot" style={{ backgroundColor: sp.color }} />
                          <strong>{sp.name}</strong>
                          <span style={{ color: "var(--text-2)" }}>
                            {formatTalkDuration(sp.secs)} · {sp.pct}%
                          </span>
                          <Pencil size={11} className="no-print" color="var(--text-2)" />
                        </button>
                      );
                    })}
                  </div>
                </div>
              )}

              {activeAudioSrc && (
                <div className="glass-card audio-player-card">
                  <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
                    <span style={{ display: "inline-flex", alignItems: "center", gap: 6, fontSize: 13, fontWeight: 600 }}>
                      <Volume2 size={15} color="var(--accent)" /> {tr("meeting.session_audio")}
                    </span>
                    <div style={{ display: "flex", gap: 6, alignItems: "center" }}>
                      {audioFiles.system_path && audioFiles.mic_path ? (
                        <>
                          <button
                            className={`btn ${audioTrack === "system" ? "btn-primary" : ""}`}
                            style={{ padding: "4px 10px", fontSize: 11.5 }}
                            onClick={() => {
                              if (audioRef.current) {
                                pendingSeekRef.current = audioRef.current.currentTime;
                              }
                              setAudioTrack("system");
                            }}
                          >
                            {tr("meeting.system_audio")}
                          </button>
                          <button
                            className={`btn ${audioTrack === "mic" ? "btn-primary" : ""}`}
                            style={{ padding: "4px 10px", fontSize: 11.5 }}
                            onClick={() => {
                              if (audioRef.current) {
                                pendingSeekRef.current = audioRef.current.currentTime;
                              }
                              setAudioTrack("mic");
                            }}
                          >
                            {tr("meeting.microphone")}
                          </button>
                        </>
                      ) : (
                        <span className="pill">
                          {audioFiles.system_path ? tr("meeting.system_audio") : tr("meeting.microphone")}
                        </span>
                      )}
                    </div>
                  </div>
                  <audio
                    ref={audioRef}
                    controls
                    preload="metadata"
                    src={activeAudioSrc}
                    onLoadedMetadata={(e) => {
                      if (pendingSeekRef.current !== null) {
                        e.currentTarget.currentTime = pendingSeekRef.current;
                        pendingSeekRef.current = null;
                      }
                    }}
                  />
                </div>
              )}

              <div className="grid-2">
                <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
                  {detail.chapters.length > 0 && (
                    <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 8 }}>
                      <strong>{tr("meeting.chapters")}</strong>
                      {detail.chapters.map((ch) => (
                        <button
                          key={ch.index}
                          className="meeting-row"
                          style={{ borderColor: "var(--glass-border)" }}
                          onClick={() => {
                            const parts = ch.start.split(":").map(Number);
                            const secs =
                              parts.length === 3
                                ? parts[0] * 3600 + parts[1] * 60 + parts[2]
                                : parts.length === 2
                                  ? parts[0] * 60 + parts[1]
                                  : 0;
                            seekAudioTo(secs);
                          }}
                        >
                          <div style={{ display: "flex", justifyContent: "space-between", width: "100%" }}>
                            <span style={{ fontWeight: 600, fontSize: 13 }}>{ch.title}</span>
                            <span className="pill">{ch.start}–{ch.end}</span>
                          </div>
                          {ch.summary && <span className="meeting-row-meta">{ch.summary}</span>}
                        </button>
                      ))}
                    </div>
                  )}

                  {detail.summary?.status === "ok" && (
                    <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                      <strong>{tr("meeting.summary")}</strong>
                      <ul style={{ margin: 0, paddingLeft: 18, fontSize: 13, lineHeight: 1.5 }}>
                        {detail.summary.summary.map((p, i) => <li key={i}>{p}</li>)}
                      </ul>
                      {detail.summary.decisions.length > 0 && (
                        <>
                          <strong>{tr("meeting.decisions")}</strong>
                          <ul style={{ margin: 0, paddingLeft: 18, fontSize: 13 }}>
                            {detail.summary.decisions.map((d, i) => <li key={i}>{d}</li>)}
                          </ul>
                        </>
                      )}
                    </div>
                  )}
                </div>

                <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                  <strong>{tr("meeting.transcript", { count: detail.lines.length })}</strong>
                  {detail.voice_suggestions.length > 0 && (
                    <div style={{ display: "flex", flexWrap: "wrap", gap: 6 }}>
                      {detail.voice_suggestions.map((s) => (
                        <button
                          key={s.labels.join("+")}
                          className="btn"
                          onClick={async () => {
                            for (const lbl of s.labels) {
                              await api.renameSpeaker(detail.row.id, lbl, s.name);
                            }
                            setDetail(await api.getMeetingDetail(detail.row.id));
                          }}
                        >
                          {s.labels.join(" + ")} → {s.name}? ✓
                        </button>
                      ))}
                    </div>
                  )}
                  <div className="transcript-list">
                    {detail.lines.map((l) => {
                      const isEditingLineSpeaker =
                        editingSpeaker?.label === l.label &&
                        editingSpeaker?.context === `line-${l.id}`;
                      return (
                        <div
                          key={l.id}
                          style={{
                            padding: "8px 10px",
                            borderRadius: 10,
                            background: activeLineId === l.id ? "var(--accent-soft)" : "transparent",
                            opacity: l.off_record ? 0.5 : 1,
                          }}
                        >
                          <div style={{ display: "flex", justifyContent: "space-between", fontSize: 11.5, marginBottom: 2 }}>
                            <span style={{ display: "inline-flex", alignItems: "center", gap: 6 }}>
                              {isEditingLineSpeaker ? (
                                <form
                                  className="inline-rename-form no-print"
                                  onSubmit={(e) => {
                                    e.preventDefault();
                                    void commitRenameSpeaker();
                                  }}
                                >
                                  <input
                                    className="inline-rename-input"
                                    value={editingSpeaker.value}
                                    onChange={(e) =>
                                      setEditingSpeaker({ ...editingSpeaker, value: e.target.value })
                                    }
                                    onKeyDown={(e) => {
                                      if (e.key === "Escape") setEditingSpeaker(null);
                                    }}
                                    placeholder={l.label}
                                    autoFocus
                                  />
                                  <button type="submit" className="btn" style={{ padding: "2px 6px", fontSize: 11 }}>
                                    <Check size={11} />
                                  </button>
                                  <button
                                    type="button"
                                    className="btn"
                                    style={{ padding: "2px 6px", fontSize: 11 }}
                                    onClick={() => setEditingSpeaker(null)}
                                  >
                                    <X size={11} />
                                  </button>
                                </form>
                              ) : (
                                <button
                                  type="button"
                                  className="speaker-inline-btn"
                                  title={`Rename ${l.speaker} (${l.label})`}
                                  onClick={() => startRenameSpeaker(l.label, l.speaker, `line-${l.id}`)}
                                >
                                  {l.speaker}
                                </button>
                              )}
                              <button
                                type="button"
                                className="timestamp-btn"
                                title="Seek & play audio at this timestamp"
                                onClick={() => seekAudioTo(l.start, l.id)}
                              >
                                {l.at}
                              </button>
                            </span>
                            <button
                              className="btn no-print"
                              style={{ padding: "2px 6px", fontSize: 11 }}
                              onClick={async () => {
                                await api.toggleOffRecord(detail.row.id, l.start, l.end, l.text, !l.off_record);
                                setDetail(await api.getMeetingDetail(detail.row.id));
                              }}
                            >
                              <EyeOff size={11} /> {l.off_record ? tr("meeting.restore") : tr("meeting.off_record")}
                            </button>
                          </div>
                          <div style={{ fontSize: 13, lineHeight: 1.45 }}>{l.text}</div>
                        </div>
                      );
                    })}
                  </div>
                </div>
              </div>
            </div>
          )}

          {tab === "settings" && settings && (
            <div style={{ maxWidth: 760, display: "flex", flexDirection: "column", gap: 14 }}>
              <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 12, flexWrap: "wrap" }}>
                <h2 style={{ margin: 0, fontSize: 20 }}>{tr("settings.title")}</h2>
                <div className="subtab-bar">
                  {(
                    [
                      ["general", tr("settings.tab_general")],
                      ["privacy", tr("settings.tab_privacy")],
                      ["mcp", tr("settings.tab_mcp")],
                      ["templates", tr("settings.tab_templates", { count: templates.length })],
                      ["routines", tr("settings.tab_routines", { count: routines.length })],
                    ] as [SettingsSubTab, string][]
                  ).map(([id, label]) => (
                    <button
                      key={id}
                      className={`btn ${settingsTab === id ? "btn-primary" : ""}`}
                      onClick={() => setSettingsTab(id)}
                    >
                      {label}
                    </button>
                  ))}
                </div>
              </div>

              {settingsTab === "general" && (
                <>

              <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                <strong>{tr("settings.ai_engine")}</strong>
                <div style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
                  {[
                    ["openai_compat", "OpenAI / Ollama"],
                    ["api", "Anthropic API"],
                    ["claude", "Claude CLI"],
                    ["codex", "Codex CLI"],
                  ].map(([id, label]) => (
                    <button
                      key={id}
                      className={`btn ${settings.summary_engine === id ? "btn-primary" : ""}`}
                      onClick={() => setSettings({ ...settings, summary_engine: id })}
                    >
                      {label}
                    </button>
                  ))}
                </div>
                {settings.summary_engine === "openai_compat" && (
                  <>
                    <div style={{ display: "flex", gap: 6, flexWrap: "wrap" }}>
                      {[
                        ["Ollama (Local)", "http://localhost:11434/v1", "llama3.1"],
                        ["LM Studio", "http://localhost:1234/v1", "local-model"],
                        ["OpenAI", "https://api.openai.com/v1", "gpt-4o-mini"],
                        ["OpenRouter", "https://openrouter.ai/api/v1", "anthropic/claude-sonnet-4"],
                      ].map(([name, url, model]) => (
                        <button
                          key={name}
                          className="btn"
                          onClick={() => setSettings({ ...settings, openai_base_url: url, openai_model: model })}
                        >
                          {name}
                        </button>
                      ))}
                    </div>
                    <input
                      className="input-field"
                      value={settings.openai_base_url}
                      onChange={(e) => setSettings({ ...settings, openai_base_url: e.target.value })}
                      placeholder="Base URL (e.g. http://localhost:11434/v1)"
                    />
                    <input
                      className="input-field"
                      value={settings.openai_model}
                      onChange={(e) => setSettings({ ...settings, openai_model: e.target.value })}
                      placeholder="Model (e.g. llama3.1)"
                    />
                  </>
                )}
                <div style={{ display: "flex", gap: 8, alignItems: "center", flexWrap: "wrap" }}>
                  <button
                    className="btn btn-primary"
                    onClick={() => void saveSettingsObj(settings)}
                  >
                    {tr("settings.save")}
                  </button>
                  <button
                    className="btn"
                    onClick={async () => {
                      const res = await api.probeEngine();
                      setProbeMsg(`${res.state}: ${res.detail}`);
                    }}
                  >
                    {tr("settings.test")}
                  </button>
                  {probeMsg && <span style={{ fontSize: 12, color: "var(--text-2)" }}>{probeMsg}</span>}
                </div>
              </div>

              <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                <strong>{tr("settings.languages_privacy")}</strong>
                <div className="grid-2">
                  <label style={{ fontSize: 12.5 }}>
                    {tr("settings.ui_language")}
                    <select
                      className="input-field"
                      style={{ marginTop: 4 }}
                      value={uiLang}
                      onChange={(e) => setSettings({ ...settings, ui_language: e.target.value })}
                    >
                      <option value="en">English</option>
                      <option value="id">Bahasa Indonesia</option>
                    </select>
                  </label>
                  <label style={{ fontSize: 12.5 }}>
                    {tr("settings.stt_language")}
                    <select
                      className="input-field"
                      style={{ marginTop: 4 }}
                      value={settings.stt_language ?? "auto"}
                      onChange={(e) => setSettings({ ...settings, stt_language: e.target.value })}
                    >
                      <option value="auto">Auto-detect</option>
                      <option value="id">Bahasa Indonesia</option>
                      <option value="en">English</option>
                      <option value="ja">Japanese</option>
                      <option value="zh">Chinese</option>
                      <option value="ko">Korean</option>
                      <option value="es">Spanish</option>
                    </select>
                  </label>
                  <label style={{ fontSize: 12.5 }}>
                    {tr("settings.summary_language")}
                    <select
                      className="input-field"
                      style={{ marginTop: 4 }}
                      value={settings.summary_language}
                      onChange={(e) => setSettings({ ...settings, summary_language: e.target.value })}
                    >
                      <option value="en">English</option>
                      <option value="id">Bahasa Indonesia</option>
                    </select>
                  </label>
                </div>
                <label style={{ display: "flex", gap: 8, alignItems: "center", fontSize: 13 }}>
                  <input
                    type="checkbox"
                    checked={settings.redact}
                    onChange={(e) => setSettings({ ...settings, redact: e.target.checked })}
                  />
                  {tr("settings.redact_label")}
                </label>
                <label style={{ display: "flex", gap: 8, alignItems: "center", fontSize: 13 }}>
                  <input
                    type="checkbox"
                    checked={Boolean(settings.voice_suggest)}
                    onChange={(e) => setSettings({ ...settings, voice_suggest: e.target.checked })}
                  />
                  {tr("settings.voice_suggest_label")}
                </label>
                <div>
                  <button className="btn btn-primary" onClick={() => void saveSettingsObj(settings)}>
                    {tr("settings.save")}
                  </button>
                </div>
              </div>

              <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                <div>
                  <strong>{tr("settings.detection_calendar")}</strong>
                  <div style={{ fontSize: 12, color: "var(--text-2)" }}>{tr("settings.detection_desc")}</div>
                </div>
                <div className="app-check-grid">
                  {DETECT_APP_CHOICES.map((appName) => (
                    <label key={appName} className="app-check-item">
                      <input
                        type="checkbox"
                        checked={settings.detect_apps.includes(appName)}
                        onChange={() => toggleDetectApp(appName)}
                      />
                      <span>{appName}</span>
                    </label>
                  ))}
                </div>
                <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                  {tr("settings.calendar_ics_path")}
                  <input
                    className="input-field"
                    placeholder={tr("settings.calendar_ics_placeholder")}
                    value={settings.calendar_ics_path ?? ""}
                    onChange={(e) =>
                      setSettings({
                        ...settings,
                        calendar_ics_path: e.target.value || null,
                      })
                    }
                  />
                </label>
                <div>
                  <button
                    className="btn btn-primary"
                    onClick={() => void saveSettingsObj({ ...settings, detect_confirmed: true })}
                  >
                    {tr("settings.save")}
                  </button>
                </div>
              </div>

              <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
                  <strong>{tr("settings.system_health")}</strong>
                  <button
                    className="btn"
                    style={{ padding: "4px 10px", fontSize: 12 }}
                    onClick={async () => setHealth(await api.getSystemHealth())}
                  >
                    <RefreshCw size={12} /> {tr("settings.refresh")}
                  </button>
                </div>
                {health && (
                  <>
                    <div className="health-grid">
                      <div className="health-item">
                        <span className="health-label">OS & Audio Backend</span>
                        <span className="health-value" title={`${health.os} · ${health.audio_backend}`}>
                          {health.os} · {health.audio_backend}
                        </span>
                      </div>
                      <div className="health-item">
                        <span className="health-label">Whisper Backend</span>
                        <span
                          className="health-value"
                          title={health.whisper_cli_path ?? health.whisper_backend}
                        >
                          {health.whisper_cli_path
                            ? `whisper-cli (${health.whisper_cli_path})`
                            : health.whisper_backend === "embedded-whisper"
                              ? "embedded-whisper"
                              : "whisper-cli (not found)"}
                        </span>
                      </div>
                      <div className="health-item">
                        <span className="health-label">Installed Whisper Models</span>
                        <span className="health-value">{health.installed_whisper_models}</span>
                      </div>
                      <div className="health-item">
                        <span className="health-label">AI Engine & Model</span>
                        <span className="health-value" title={`${health.ai_engine} · ${health.ai_model}`}>
                          {health.ai_engine} · {health.ai_model}
                        </span>
                      </div>
                    </div>
                    <div className="health-item">
                      <span className="health-label">Sessions Root</span>
                      <span className="health-value" style={{ fontSize: 12 }} title={health.sessions_root}>
                        {health.sessions_root}
                      </span>
                    </div>
                    {health.warnings.length > 0 && (
                      <div style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 11.5, color: "var(--warn)" }}>
                        {health.warnings.map((w, idx) => (
                          <span key={idx}>• {w}</span>
                        ))}
                      </div>
                    )}
                  </>
                )}
              </div>

              <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 8 }}>
                <strong>{tr("settings.local_models")}</strong>
                {platform && (
                  <div style={{ fontSize: 12.5, color: "var(--text-2)" }}>
                    Platform: <strong>{platform.os}</strong> · Audio backend: <strong>{platform.backend_name}</strong>
                  </div>
                )}
                {models.map((m) => {
                  const isDownloading = downloadingModelId === m.id;
                  const pct =
                    isDownloading && downloadProgress?.model_id === m.id
                      ? Math.min(100, Math.max(0, Math.round(downloadProgress.percent)))
                      : 0;
                  return (
                    <div key={m.id} className="model-row">
                      <div className="model-row-top">
                        <span>{m.name}</span>
                        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                          <span className="pill">
                            {m.installed ? tr("settings.installed") : tr("settings.not_downloaded")}
                          </span>
                          {!m.installed && (
                            <button
                              className="btn"
                              style={{ padding: "4px 10px", fontSize: 12 }}
                              disabled={downloadingModelId !== null}
                              onClick={() => void handleDownloadModel(m.id)}
                            >
                              <Download size={12} />{" "}
                              {isDownloading
                                ? tr("settings.downloading_pct", { percent: pct })
                                : tr("settings.download")}
                            </button>
                          )}
                        </div>
                      </div>
                      {isDownloading && (
                        <div className="model-progress-wrap">
                          <div className="progress-track">
                            <div className="progress-fill" style={{ width: `${pct}%` }} />
                          </div>
                          <span className="progress-pct">{pct}%</span>
                        </div>
                      )}
                    </div>
                  );
                })}
              </div>
                </>
              )}

              {settingsTab === "privacy" && (
                <div style={{ display: "flex", flexDirection: "column", gap: 14 }}>
                  <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                    <span style={{ display: "inline-flex", alignItems: "center", gap: 6, fontWeight: 700, fontSize: 14 }}>
                      <Lock size={15} color="var(--accent)" /> {tr("privacy.secrets_title")}
                    </span>
                    <div style={{ fontSize: 12, color: "var(--text-2)" }}>{tr("privacy.secrets_desc")}</div>
                    <textarea
                      rows={6}
                      className="input-field"
                      style={{ fontFamily: "ui-monospace, SFMono-Regular, Menlo, monospace", fontSize: 12.5 }}
                      placeholder={tr("privacy.secrets_placeholder")}
                      value={secretsText}
                      onChange={(e) => setSecretsText(e.target.value)}
                    />
                    <div>
                      <button
                        className="btn btn-primary"
                        disabled={savingSecrets}
                        onClick={() => void handleSaveSecrets()}
                      >
                        {tr("privacy.save_secrets")}
                      </button>
                    </div>
                  </div>

                  <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                    <span style={{ display: "inline-flex", alignItems: "center", gap: 6, fontWeight: 700, fontSize: 14 }}>
                      <BookOpen size={15} color="var(--accent)" /> {tr("privacy.vocab_title")}
                    </span>
                    <div style={{ fontSize: 12, color: "var(--text-2)" }}>{tr("privacy.vocab_desc")}</div>
                    <textarea
                      rows={6}
                      className="input-field"
                      style={{ fontFamily: "ui-monospace, SFMono-Regular, Menlo, monospace", fontSize: 12.5 }}
                      placeholder={tr("privacy.vocab_placeholder")}
                      value={vocabularyText}
                      onChange={(e) => setVocabularyText(e.target.value)}
                    />
                    <div>
                      <button
                        className="btn btn-primary"
                        disabled={savingVocab}
                        onClick={() => void handleSaveVocabulary()}
                      >
                        {tr("privacy.save_vocab")}
                      </button>
                    </div>
                  </div>
                </div>
              )}

              {settingsTab === "mcp" && (
                <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 12 }}>
                  <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 10, flexWrap: "wrap" }}>
                    <span style={{ display: "inline-flex", alignItems: "center", gap: 6, fontWeight: 700, fontSize: 14 }}>
                      <Terminal size={15} color="var(--accent)" /> {tr("mcp.title")}
                    </span>
                    <button
                      className="btn btn-primary"
                      disabled={!mcpConfig}
                      onClick={() => void handleCopyMcpJson()}
                    >
                      <Copy size={13} /> {tr("mcp.copy_json")}
                    </button>
                  </div>
                  <div style={{ fontSize: 12, color: "var(--text-2)" }}>{tr("mcp.desc")}</div>
                  <pre className="code-snippet">
                    {mcpConfig ? JSON.stringify(mcpConfig, null, 2) : "{}"}
                  </pre>
                </div>
              )}

              {settingsTab === "templates" && (
                <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
                  <div className="glass-card" style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 10 }}>
                    <div>
                      <strong>{tr("templates.title")}</strong>
                      <div style={{ fontSize: 12, color: "var(--text-2)" }}>
                        {tr("templates.desc")}
                      </div>
                    </div>
                    <button
                      className="btn btn-primary"
                      onClick={() =>
                        setTplDraft({
                          id: "",
                          name: "",
                          description: "",
                          instructions: "",
                          builtin: false,
                        })
                      }
                    >
                      <Plus size={13} /> {tr("templates.new")}
                    </button>
                  </div>

                  {tplDraft && (
                    <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10, borderColor: "var(--accent)" }}>
                      <strong>{tplDraft.id ? `Edit Template (${tplDraft.id})` : "Create Custom Template"}</strong>
                      <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                        Name
                        <input
                          className="input-field"
                          placeholder="e.g. Architecture Decision Sync"
                          value={tplDraft.name}
                          onChange={(e) => setTplDraft({ ...tplDraft, name: e.target.value })}
                        />
                      </label>
                      <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                        Description
                        <input
                          className="input-field"
                          placeholder="Short description shown in template picker"
                          value={tplDraft.description}
                          onChange={(e) => setTplDraft({ ...tplDraft, description: e.target.value })}
                        />
                      </label>
                      <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                        Prompt Instructions
                        <textarea
                          rows={4}
                          className="input-field"
                          placeholder="- Highlight trade-offs, open risks, and final sign-offs..."
                          value={tplDraft.instructions}
                          onChange={(e) => setTplDraft({ ...tplDraft, instructions: e.target.value })}
                        />
                      </label>
                      <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
                        <button className="btn" onClick={() => setTplDraft(null)}>
                          Cancel
                        </button>
                        <button
                          className="btn btn-primary"
                          disabled={!tplDraft.name.trim()}
                          onClick={() => void handleSaveTemplate()}
                        >
                          Save Template
                        </button>
                      </div>
                    </div>
                  )}

                  {templates.map((tpl) => (
                    <div key={tpl.id} className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 6 }}>
                      <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8 }}>
                        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                          <strong>{tpl.name}</strong>
                          <span className="pill">{tpl.builtin ? "Built-in" : "Custom"}</span>
                          <span style={{ fontSize: 11.5, color: "var(--text-2)" }}>{tpl.id}</span>
                        </div>
                        <div style={{ display: "flex", gap: 6 }}>
                          {tpl.builtin ? (
                            <button
                              className="btn"
                              style={{ padding: "4px 10px", fontSize: 12 }}
                              onClick={() =>
                                setTplDraft({
                                  id: "",
                                  name: `${tpl.name} (Custom)`,
                                  description: tpl.description,
                                  instructions: tpl.instructions,
                                  builtin: false,
                                })
                              }
                            >
                              <Copy size={12} /> Duplicate
                            </button>
                          ) : (
                            <>
                              <button
                                className="btn"
                                style={{ padding: "4px 10px", fontSize: 12 }}
                                onClick={() => setTplDraft({ ...tpl })}
                              >
                                <Pencil size={12} /> Edit
                              </button>
                              <button
                                className="btn"
                                style={{ padding: "4px 10px", fontSize: 12, color: "var(--danger)" }}
                                onClick={() => void handleDeleteTemplate(tpl.id)}
                              >
                                <Trash2 size={12} /> Delete
                              </button>
                            </>
                          )}
                        </div>
                      </div>
                      {tpl.description && (
                        <span style={{ fontSize: 12.5, color: "var(--text-2)" }}>{tpl.description}</span>
                      )}
                      {tpl.instructions && (
                        <pre
                          style={{
                            margin: 0,
                            padding: "8px 10px",
                            borderRadius: 10,
                            background: "var(--glass)",
                            border: "1px solid var(--glass-border)",
                            fontSize: 11.5,
                            whiteSpace: "pre-wrap",
                            fontFamily: "inherit",
                          }}
                        >
                          {tpl.instructions}
                        </pre>
                      )}
                    </div>
                  ))}
                </div>
              )}

              {settingsTab === "routines" && (
                <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
                  <div className="glass-card" style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 10 }}>
                    <div>
                      <strong>{tr("routines.title")}</strong>
                      <div style={{ fontSize: 12, color: "var(--text-2)" }}>
                        {tr("routines.desc")}
                      </div>
                    </div>
                    <button
                      className="btn btn-primary"
                      onClick={() =>
                        setRoutineDraft({
                          id: "",
                          name: "",
                          enabled: true,
                          match_title: null,
                          match_app: null,
                          match_visibility: null,
                          template_id: null,
                          export_dir: null,
                          export_format: "md",
                        })
                      }
                    >
                      <Plus size={13} /> {tr("routines.new")}
                    </button>
                  </div>

                  {routineDraft && (
                    <div className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 10, borderColor: "var(--accent)" }}>
                      <strong>{routineDraft.id ? `Edit Routine (${routineDraft.id})` : "Create Post-Meeting Routine"}</strong>
                      <div className="grid-2">
                        <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                          Rule Name
                          <input
                            className="input-field"
                            placeholder="e.g. Daily Standups → Obsidian"
                            value={routineDraft.name}
                            onChange={(e) => setRoutineDraft({ ...routineDraft, name: e.target.value })}
                          />
                        </label>
                        <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                          Match Title (optional substring)
                          <input
                            className="input-field"
                            placeholder="e.g. standup (blank = any)"
                            value={routineDraft.match_title ?? ""}
                            onChange={(e) =>
                              setRoutineDraft({ ...routineDraft, match_title: e.target.value || null })
                            }
                          />
                        </label>
                        <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                          Match App (optional)
                          <input
                            className="input-field"
                            placeholder="e.g. chrome, zoom, manual"
                            value={routineDraft.match_app ?? ""}
                            onChange={(e) =>
                              setRoutineDraft({ ...routineDraft, match_app: e.target.value || null })
                            }
                          />
                        </label>
                        <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                          Match Visibility
                          <select
                            className="input-field"
                            value={routineDraft.match_visibility ?? ""}
                            onChange={(e) =>
                              setRoutineDraft({
                                ...routineDraft,
                                match_visibility: e.target.value || null,
                              })
                            }
                          >
                            <option value="">Any visibility</option>
                            <option value="tim">Team (tim)</option>
                            <option value="privat">Private (privat)</option>
                          </select>
                        </label>
                        <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                          Auto-select Summary Template
                          <select
                            className="input-field"
                            value={routineDraft.template_id ?? ""}
                            onChange={(e) =>
                              setRoutineDraft({
                                ...routineDraft,
                                template_id: e.target.value || null,
                              })
                            }
                          >
                            <option value="">None (use default/manual)</option>
                            {templates.map((t) => (
                              <option key={t.id} value={t.id}>
                                {t.name}
                              </option>
                            ))}
                          </select>
                        </label>
                        <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                          Export Format
                          <select
                            className="input-field"
                            value={routineDraft.export_format}
                            onChange={(e) =>
                              setRoutineDraft({ ...routineDraft, export_format: e.target.value })
                            }
                          >
                            <option value="md">Markdown (.md)</option>
                            <option value="html">HTML (.html)</option>
                          </select>
                        </label>
                      </div>
                      <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
                        Auto-Export Folder (e.g. Obsidian vault subfolder)
                        <input
                          className="input-field"
                          placeholder="/Users/you/Documents/Obsidian/Meetings"
                          value={routineDraft.export_dir ?? ""}
                          onChange={(e) =>
                            setRoutineDraft({ ...routineDraft, export_dir: e.target.value || null })
                          }
                        />
                      </label>
                      <label style={{ display: "flex", gap: 8, alignItems: "center", fontSize: 12.5 }}>
                        <input
                          type="checkbox"
                          checked={routineDraft.enabled}
                          onChange={(e) =>
                            setRoutineDraft({ ...routineDraft, enabled: e.target.checked })
                          }
                        />
                        Rule enabled
                      </label>
                      <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
                        <button className="btn" onClick={() => setRoutineDraft(null)}>
                          Cancel
                        </button>
                        <button
                          className="btn btn-primary"
                          disabled={!routineDraft.name.trim()}
                          onClick={() => void handleSaveRoutine()}
                        >
                          Save Routine
                        </button>
                      </div>
                    </div>
                  )}

                  {routines.length === 0 ? (
                    <div className="glass-card" style={{ fontSize: 12.5, color: "var(--text-2)" }}>
                      No post-meeting routines configured yet. Create one to auto-apply templates or export notes to Obsidian.
                    </div>
                  ) : (
                    routines.map((rule) => (
                      <div key={rule.id} className="glass-card" style={{ display: "flex", flexDirection: "column", gap: 8 }}>
                        <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
                          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                            <strong>{rule.name}</strong>
                            <span className={`pill ${rule.enabled ? "" : "pill-medium"}`}>
                              {rule.enabled ? "Enabled" : "Paused"}
                            </span>
                            <span className="pill">{rule.export_format.toUpperCase()}</span>
                          </div>
                          <div style={{ display: "flex", gap: 6 }}>
                            <button
                              className="btn"
                              style={{ padding: "4px 10px", fontSize: 12 }}
                              onClick={() => void handleToggleRoutine(rule)}
                            >
                              {rule.enabled ? "Pause" : "Enable"}
                            </button>
                            <button
                              className="btn"
                              style={{ padding: "4px 10px", fontSize: 12 }}
                              onClick={() => setRoutineDraft({ ...rule })}
                            >
                              <Pencil size={12} /> Edit
                            </button>
                            <button
                              className="btn"
                              style={{ padding: "4px 10px", fontSize: 12, color: "var(--danger)" }}
                              onClick={() => void handleDeleteRoutine(rule.id)}
                            >
                              <Trash2 size={12} /> Delete
                            </button>
                          </div>
                        </div>
                        <div style={{ fontSize: 12, color: "var(--text-2)", display: "flex", flexWrap: "wrap", gap: 10 }}>
                          <span>Title: <strong>{rule.match_title ?? "Any"}</strong></span>
                          <span>App: <strong>{rule.match_app ?? "Any"}</strong></span>
                          <span>Visibility: <strong>{rule.match_visibility ?? "Any"}</strong></span>
                          <span>Template: <strong>{rule.template_id ?? "None"}</strong></span>
                        </div>
                        {rule.export_dir && (
                          <div style={{ fontSize: 12, color: "var(--text-2)" }}>
                            Export folder: <code>{rule.export_dir}</code>
                          </div>
                        )}
                      </div>
                    ))
                  )}
                </div>
              )}
            </div>
          )}
        </div>
      </main>

      {importOpen && (
        <div
          className="modal-backdrop"
          onClick={() => {
            if (!importing) setImportOpen(false);
          }}
        >
          <div className="modal-card" onClick={(e) => e.stopPropagation()}>
            <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
              <strong style={{ fontSize: 15 }}>{tr("modal.import_wav")}</strong>
              <button
                className="btn"
                style={{ padding: "4px 8px" }}
                disabled={importing}
                onClick={() => setImportOpen(false)}
              >
                <X size={13} />
              </button>
            </div>
            <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
              {tr("modal.wav_path")}
              <input
                className="input-field"
                placeholder="/path/to/recording.wav"
                value={importPath}
                onChange={(e) => setImportPath(e.target.value)}
                autoFocus
              />
            </label>
            <label style={{ display: "flex", flexDirection: "column", gap: 4, fontSize: 12.5 }}>
              {tr("modal.title_opt")}
              <input
                className="input-field"
                placeholder="Defaults to WAV filename"
                value={importTitle}
                onChange={(e) => setImportTitle(e.target.value)}
              />
            </label>
            <label style={{ display: "flex", gap: 8, alignItems: "center", fontSize: 12.5 }}>
              <input
                type="checkbox"
                checked={importTranscribe && models.some((m) => m.group === "whisper" && m.installed)}
                disabled={!models.some((m) => m.group === "whisper" && m.installed)}
                onChange={(e) => setImportTranscribe(e.target.checked)}
              />
              {models.some((m) => m.group === "whisper" && m.installed)
                ? "Transcribe immediately after import"
                : "Download a Whisper model in Settings to auto-transcribe"}
            </label>
            <div style={{ display: "flex", justifyContent: "flex-end", gap: 8, marginTop: 4 }}>
              <button className="btn" disabled={importing} onClick={() => setImportOpen(false)}>
                {tr("modal.cancel")}
              </button>
              <button
                className="btn btn-primary"
                disabled={importing || !importPath.trim()}
                onClick={() => void handleImportWav()}
              >
                <Upload size={13} /> {importing ? tr("modal.importing") : tr("modal.import")}
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
