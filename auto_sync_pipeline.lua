-- @description Fast Syncs — AI dubbing sync for REAPER
-- @author darpantimsina72
-- @version 0.15.23
-- @about
--   Transcribes your Dialogue VO and Dub tracks, asks Gemini which dubbed clip
--   means the same thing as which English clip, and moves each dubbed clip to
--   its English clip's position. Also bundles the dubbing app (translate +
--   text-to-speech + placement) in the same window.
--
--   After installing, run the script once — it will offer to create the Python
--   environment it needs.
--
-- @changelog
--   See the release notes for this version on GitHub.
--
-- NOTE: @version above is checked against the VERSION file by
-- .github/workflows/release.yml. Bump both together or the release fails.
-- ============================================================
-- AUTO SYNC PIPELINE v1.1
-- One-click: Collect → AI Match → Place items on timeline
--
-- Workflow:
--   1. Reads all items from "Dialogue VO" and "Dub" tracks
--   2. Writes a config JSON with source paths + chunk offsets
--   3. Calls sync_matcher.py (AI transcribes + matches)
--   4. Reads results and moves Dub items to matched positions
--   5. Moves unmatched items to "Un sync" track
--
-- Requirements:
--   - ReaImGui extension (free, install via ReaPack). The UI is a ReaImGui
--     window; if it's missing the script shows one-time install steps and exits.
--   - Python 3.9+ (3.11+ recommended)
--   - One-time install: setup.bat (Windows) / setup.sh (macOS) builds ./venv.
--     Thin-client (server) mode needs only the standard library; direct mode
--     adds google-genai + soundfile (install with:  setup.bat --direct)
--   - sync_matcher.py + run_sync.py in the SAME folder as this script
--
-- How to run:
--   Actions > Show action list > New action > Load ReaScript
--   Select this file, then Run
-- ============================================================

-- Dual-mode (v0.5): normally this file is a standalone REAPER action with
-- its own window. The dubbing panel dofile()s it with __FASTSYNC_EMBED set,
-- which turns it into a MODULE: no window/context/defer/ClearConsole of its
-- own — it returns a table whose render()/poll() the dub panel drives inside
-- its "Auto Sync" tab, sharing the dub panel's ImGui context. Because it is
-- dofile'd, this whole file is its own Lua chunk with a fresh 200-local
-- budget (the dub panel is already at that limit).
local EMBED = (rawget(_G, "__FASTSYNC_EMBED") == true)

-- ── DEFAULT SETTINGS  (dialog lets you change these) ─────
local TRACK_VO_NAME    = "Dialogue VO"
local TRACK_DUB_NAME   = "Dub"
local TRACK_UNSYNC     = "Un sync"
local DUB_LANGUAGE     = "ne"
local MATCH_MODE       = "gemini"      -- locked: Gemini semantic matching only

-- Transcription provider — which service turns audio → text:
--   elevenlabs | gemini
local ASR_PROVIDER     = "elevenlabs"

-- Matching always uses Gemini. Backend chooses HOW to call it:
--   vertex  = Google Cloud service-account JSON (fast, no rate limits)
--   rest    = Google AI Studio API key (AIza...), Gemini's native endpoint
--   gateway = an OpenAI-compatible proxy serving Gemini (e.g. an internal
--             LiteLLM gateway). Uses {GEMINI_BASE_URL}/v1/chat/completions
--             with the Gemini key sent as a Bearer token (often "sk-...").
local GEMINI_BACKEND   = "vertex"

-- Gemini model — edit freely. Look up current names at
-- https://ai.google.dev/gemini-api/docs/models  (or check Vertex Model Garden).
local GEMINI_MODEL     = "gemini-2.5-pro"

-- Base URL for the OpenAI-compatible gateway. Only used when
-- GEMINI_BACKEND = "gateway". Example: https://your-gateway.example.com
-- Blank = not used (vertex/rest talk to Google directly).
local GEMINI_BASE_URL  = ""

-- Per-provider keys. Stored locally in sync_pipeline_settings.json (gitignored).
local ELEVENLABS_KEY   = ""
local GEMINI_KEY       = ""

-- Path to a Google Cloud service-account JSON for Vertex AI. Blank = look
-- for "vertex_key.json" next to this script.
local VERTEX_KEY_PATH  = ""

-- Server proxy (thin-client mode). When API_BASE is set, every AI call is
-- routed through your server, which holds the real provider keys — so the
-- ElevenLabs/Gemini keys above can stay blank on shared machines. API_TOKEN
-- is the per-user access token you issued. Blank API_BASE = direct/local mode.
-- API_BASE is the EFFECTIVE value handed to Python; it is derived from
-- CONN_MODE + SERVER_URL by _apply_conn_mode(), never edited directly.
local API_BASE         = ""
local API_TOKEN        = ""

-- Connection mode — the single top-level choice the dialog presents:
--   "server"  : route everything through your proxy (SERVER_URL + API_TOKEN)
--   "studio"  : direct, Google AI Studio key (AIza…)      -> gemini_backend rest
--   "vertex"  : direct, Google service account JSON        -> gemini_backend vertex
--   "gateway" : direct, OpenAI-compatible LiteLLM base URL -> gemini_backend gateway
-- SERVER_URL is remembered separately from API_BASE so toggling modes never
-- loses the typed proxy URL. _apply_conn_mode() maps CONN_MODE onto the
-- underlying API_BASE / GEMINI_BACKEND that the rest of the code + Python read.
local CONN_MODE        = "vertex"
local SERVER_URL       = ""

-- Dubbing script content. Pasted directly into the dialog. Reaper's input
-- box collapses newlines on macOS, so use "||" between paragraphs — the
-- save step converts those to real newlines.
local SCRIPT_TEXT      = ""

-- Resolved at runtime by find_python() — never exposed in the dialog.
local PYTHON_CMD       = ""
-- ─────────────────────────────────────────────────────────


-- ═══════════════════════════════════════════════════════════
-- PERSISTENT SETTINGS (saved to settings.json next to script)
-- ═══════════════════════════════════════════════════════════

local function get_settings_path()
  local info = debug.getinfo(1, "S")
  local src  = info.source:match("@(.+)") or ""
  local dir  = src:match("(.+)[/\\]") or "."
  return dir .. "/sync_pipeline_settings.json"
end

-- Coerce free-text values to what the Python side accepts, so a typo or a
-- stray capital letter ("Gemini", "VERTEX") can never crash argparse.
-- Defined BEFORE load_settings so its body can see them (lexical scoping).
local function _norm_mode(m)
  -- Gemini semantic matching is the ONLY supported mode. Legacy settings
  -- files may still say hybrid/duration — coerce them. If Gemini fails the
  -- Python side hard-errors (exit 1) instead of falling back.
  return "gemini"
end

local function _norm_backend(b)
  b = tostring(b or ""):lower()
  if b ~= "vertex" and b ~= "rest" and b ~= "gateway" and b ~= "auto" then
    b = "vertex"
  end
  return b
end

local function _norm_conn_mode(m)
  m = tostring(m or ""):lower()
  if m ~= "server" and m ~= "studio" and m ~= "vertex" and m ~= "gateway" then
    return nil   -- caller derives from legacy fields
  end
  return m
end

-- Map the single CONN_MODE choice onto the underlying values the rest of the
-- code and the Python worker actually read (API_BASE gates proxy mode;
-- GEMINI_BACKEND selects how Gemini is called). Idempotent — safe to call every
-- UI frame and again right before a run/save.
local function _apply_conn_mode()
  if CONN_MODE == "server" then
    API_BASE = SERVER_URL          -- non-empty URL turns the proxy on
  else
    API_BASE = ""                  -- direct: never route through a proxy
    if     CONN_MODE == "studio"  then GEMINI_BACKEND = "rest"
    elseif CONN_MODE == "vertex"  then GEMINI_BACKEND = "vertex"
    elseif CONN_MODE == "gateway" then GEMINI_BACKEND = "gateway" end
  end
end

local function load_settings()
  local path = get_settings_path()
  local f = io.open(path, "r")
  if not f then return end
  local content = f:read("*a")
  f:close()

  -- Simple JSON parsing for flat key-value pairs.
  -- IMPORTANT: unescape \\ and \" — save_settings() escapes them, so without
  -- this a Windows path like C:\Users\... doubles its backslashes on every
  -- save/load cycle (C:\\Users → C:\\\\Users → ...) and slowly corrupts.
  local function jval(key)
    local val = content:match('"' .. key .. '"%s*:%s*"([^"]*)"')
    if val then val = val:gsub('\\(["\\])', '%1') end
    return val
  end

  local v
  v = jval("track_vo")         if v and v ~= "" then TRACK_VO_NAME    = v end
  v = jval("track_dub")        if v and v ~= "" then TRACK_DUB_NAME   = v end
  v = jval("language")         if v and v ~= "" then DUB_LANGUAGE     = v end
  v = jval("match_mode")       if v and v ~= "" then MATCH_MODE       = v end
  v = jval("asr_provider")     if v and v ~= "" then ASR_PROVIDER     = v end
  v = jval("gemini_backend")   if v and v ~= "" then GEMINI_BACKEND   = v end
  v = jval("gemini_model")     if v and v ~= "" then GEMINI_MODEL     = v end
  v = jval("gemini_base_url")  if v then GEMINI_BASE_URL = v end

  -- Per-provider keys
  v = jval("elevenlabs_key")   if v then ELEVENLABS_KEY  = v end
  v = jval("gemini_key")       if v then GEMINI_KEY      = v end
  v = jval("vertex_key_path")  if v then VERTEX_KEY_PATH = v end
  v = jval("api_base")         if v then API_BASE        = v end
  v = jval("api_token")        if v then API_TOKEN       = v end
  -- SERVER_URL remembers the proxy URL across mode toggles; fall back to the
  -- legacy api_base value so older settings files still load their server.
  v = jval("server_url")
  if v and v ~= "" then SERVER_URL = v
  elseif API_BASE ~= "" then SERVER_URL = API_BASE end

  -- Transcription is locked to ElevenLabs. Coerce any legacy value
  -- (gemini/bhashini/openai) so nothing else can leak in from an old or
  -- hand-edited settings.json.
  ASR_PROVIDER = "elevenlabs"
  -- Same for mode/backend — a hand-edited or legacy settings.json must never
  -- feed a value the Python argparse would reject.
  MATCH_MODE     = _norm_mode(MATCH_MODE)
  GEMINI_BACKEND = _norm_backend(GEMINI_BACKEND)

  -- Connection mode: use the saved value, else derive from legacy fields so
  -- existing installs land on the right mode without re-picking it.
  CONN_MODE = _norm_conn_mode(jval("conn_mode"))
  if not CONN_MODE then
    if API_BASE ~= "" then CONN_MODE = "server"
    elseif GEMINI_BACKEND == "rest"    then CONN_MODE = "studio"
    elseif GEMINI_BACKEND == "gateway" then CONN_MODE = "gateway"
    else CONN_MODE = "vertex" end
  end

  -- Multi-line script_text needs special parsing (jval bails at first quote).
  -- Capture between "script_text":" ... " just before the next key line.
  do
    local raw = content:match('"script_text"%s*:%s*"(.-)"%s*[,}]')
    if raw then
      raw = raw:gsub('\\"', '"'):gsub('\\n', '\n'):gsub('\\t', '\t'):gsub('\\\\', '\\')
      SCRIPT_TEXT = raw
    end
  end

  -- Legacy migration from earlier versions
  v = jval("api_key")
  if v and v ~= "" and ELEVENLABS_KEY == "" then
    ELEVENLABS_KEY = v
  end

  v = jval("python_cmd")       if v and v ~= "" then PYTHON_CMD = v end

  -- Reconcile API_BASE / GEMINI_BACKEND to the chosen connection mode.
  _apply_conn_mode()
end

-- Re-read ONLY the credentials from disk. When embedded, the dub panel's
-- Settings tab owns them and writes them here on every save; this tab must
-- never write back a stale in-memory copy over a newer one. The tab's own
-- fields (tracks, language, match mode, script text) are left untouched, so
-- calling this right before a save cannot lose an edit the user just made.
local function _reload_shared_credentials()
  local f = io.open(get_settings_path(), "r")
  if not f then return end
  local content = f:read("*a")
  f:close()
  local function jval(key)
    local val = content:match('"' .. key .. '"%s*:%s*"([^"]*)"')
    if val then val = val:gsub('\\(["\\])', '%1') end
    return val
  end
  local v
  v = jval("elevenlabs_key")   if v then ELEVENLABS_KEY  = v end
  v = jval("gemini_key")       if v then GEMINI_KEY      = v end
  v = jval("vertex_key_path")  if v then VERTEX_KEY_PATH = v end
  v = jval("gemini_base_url")  if v then GEMINI_BASE_URL = v end
  v = jval("gemini_model")     if v and v ~= "" then GEMINI_MODEL = v end
  v = jval("api_token")        if v then API_TOKEN       = v end
  v = jval("server_url")       if v and v ~= "" then SERVER_URL = v end
  local cm = _norm_conn_mode(jval("conn_mode"))
  if cm then CONN_MODE = cm end
  _apply_conn_mode()
end

local function save_settings()
  -- Credentials belong to the Settings tab when embedded — take the on-disk
  -- values, not ours, so saving this tab's own fields cannot revert a key.
  if EMBED then _reload_shared_credentials() end

  local path = get_settings_path()
  local f = io.open(path, "w")
  if not f then return end

  -- Escape backslashes and quotes for JSON
  local function je(s)
    s = tostring(s or "")
    s = s:gsub('\\', '\\\\')
    s = s:gsub('"', '\\"')
    return s
  end

  -- Escape newlines/tabs/quotes for JSON string value.
  local function jstr(s)
    s = tostring(s or "")
    s = s:gsub('\\', '\\\\')
    s = s:gsub('"',  '\\"')
    s = s:gsub('\n', '\\n')
    s = s:gsub('\r', '\\r')
    s = s:gsub('\t', '\\t')
    return s
  end

  -- The matcher appends "/v1/chat/completions" itself, so strip a pasted
  -- endpoint path, a chat-UI "/ui" path (it serves HTML and bounces API calls
  -- to a login page) and any trailing slash before this value is saved.
  GEMINI_BASE_URL = (GEMINI_BASE_URL or ""):gsub("^%s+", ""):gsub("%s+$", "")
    :gsub("/+$", "")
    :gsub("/[Cc][Hh][Aa][Tt]/[Cc][Oo][Mm][Pp][Ll][Ee][Tt][Ii][Oo][Nn][Ss]$", "")
    :gsub("/[Uu][Ii]$", "")
    :gsub("/+$", "")

  f:write('{\n')
  f:write(string.format('  "track_vo": "%s",\n',         je(TRACK_VO_NAME)))
  f:write(string.format('  "track_dub": "%s",\n',        je(TRACK_DUB_NAME)))
  f:write(string.format('  "language": "%s",\n',         je(DUB_LANGUAGE)))
  f:write(string.format('  "match_mode": "%s",\n',       je(MATCH_MODE)))
  f:write(string.format('  "asr_provider": "%s",\n',     je(ASR_PROVIDER)))
  f:write(string.format('  "gemini_backend": "%s",\n',   je(GEMINI_BACKEND)))
  f:write(string.format('  "gemini_model": "%s",\n',     je(GEMINI_MODEL)))
  f:write(string.format('  "gemini_base_url": "%s",\n',  je(GEMINI_BASE_URL)))
  f:write(string.format('  "elevenlabs_key": "%s",\n',   je(ELEVENLABS_KEY)))
  f:write(string.format('  "gemini_key": "%s",\n',       je(GEMINI_KEY)))
  f:write(string.format('  "vertex_key_path": "%s",\n',  je(VERTEX_KEY_PATH)))
  f:write(string.format('  "api_base": "%s",\n',         je(API_BASE)))
  f:write(string.format('  "api_token": "%s",\n',        je(API_TOKEN)))
  f:write(string.format('  "conn_mode": "%s",\n',        je(CONN_MODE)))
  f:write(string.format('  "server_url": "%s",\n',       je(SERVER_URL)))
  -- Persist the user-pinned interpreter override; without this line a
  -- hand-edited "python_cmd" would be erased on the next dialog OK.
  f:write(string.format('  "python_cmd": "%s",\n',       je(PYTHON_CMD)))
  f:write(string.format('  "script_text": "%s"\n',       jstr(SCRIPT_TEXT)))
  f:write('}\n')
  f:close()
end

-- Load saved settings on script start
load_settings()


-- ═══════════════════════════════════════════════════════════
-- GUI (ReaImGui) — state + shared helpers
-- ═══════════════════════════════════════════════════════════
-- The front-end is a single ReaImGui window that walks through four phases:
--   setup → running → success → failure
-- ReaImGui is REQUIRED. If it is not installed, main() shows a one-time
-- install prompt (with the ReaPack steps) and exits without doing anything.

local function _mask_key(key)
  if not key or key == "" then return "" end
  if #key <= 10 then return string.rep("*", #key) end
  return key:sub(1, 4) .. string.rep("*", #key - 8) .. key:sub(-4)
end

-- ── UI state machine ──────────────────────────────────────
local _ui_ctx          = nil
local _ui_phase        = "setup"   -- setup | running | success | failure
local _ui_banner       = nil       -- { kind = "error"|"info"|"warn", text }
local _ui_setup_card   = nil       -- transient info card over the setup form
local _ui_window_open  = true
local _ui_step_label   = "Preparing…"
local _ui_step_idx     = 0         -- 0..3
local _ui_font         = nil       -- Unicode/Indic-capable font for log lines
local _ui_result       = nil       -- success summary text
local _ui_failure      = nil       -- { error_tail, log_path }
local _log_buffer      = {}        -- ring of last ~500 log lines for display
local _log_autoscroll  = true
local _ui_show_keys    = false     -- toggle plaintext key display

-- Progress tracking (drives the progress bar + per-step detail)
local _ui_progress     = 0.0
local _ui_en_total     = 0
local _ui_dub_total    = 0
local _ui_en_done      = 0
local _ui_dub_done     = 0
local _poll_step_phase = 0         -- 1=EN transcribe, 2=DUB, 3=Gemini, 4=apply
local _ui_cancelled    = false
local _ui_results_rows = {}        -- per-clip rows for the success table

-- Poll state — shared by the running-phase renderer and the poller. Declared
-- here (before the UI renderers) so both capture the same upvalues.
local _poll_log_path     = nil
local _poll_done_path    = nil
local _poll_results_path = nil
local _poll_dub_items    = nil
local _poll_last_size    = 0
local _poll_start_time   = 0

-- Version-safe BeginDisabled / EndDisabled (older ReaImGui lacks them).
local function _ui_begin_disabled(ctx, cond)
  if reaper.ImGui_BeginDisabled then reaper.ImGui_BeginDisabled(ctx, cond) end
end
local function _ui_end_disabled(ctx)
  if reaper.ImGui_EndDisabled then reaper.ImGui_EndDisabled(ctx) end
end

local function log_append(line)
  if not line or line == "" then return end
  _log_buffer[#_log_buffer + 1] = line
  if #_log_buffer > 500 then table.remove(_log_buffer, 1) end
end

local function ui_set_banner(kind, text) _ui_banner = { kind = kind, text = text } end
local function ui_clear_banner() _ui_banner = nil end

-- Version-safe child-window border flag. ReaImGui renamed this across
-- releases (ChildFlags_Border → ChildFlags_Borders).
local function _child_border_flag()
  if reaper.ImGui_ChildFlags_Borders then return reaper.ImGui_ChildFlags_Borders() end
  if reaper.ImGui_ChildFlags_Border  then return reaper.ImGui_ChildFlags_Border()  end
  return 0
end

-- Robust ReaImGui detection. Some installs register the symbol before the
-- extension is fully loaded, so APIExists alone can be a false positive that
-- then crashes the unprotected ImGui_CreateContext in main(). Probe with a
-- real CreateContext whenever the function is callable, and trust that.
local function imgui_available()
  if reaper.ImGui_CreateContext ~= nil then
    local ok, ctx = pcall(reaper.ImGui_CreateContext, 'probe')
    if ok and ctx then
      if reaper.ImGui_DestroyContext then pcall(reaper.ImGui_DestroyContext, ctx) end
      return true
    end
    return false   -- symbol present but not actually usable yet
  end
  -- Not even a callable symbol; last-resort registry check.
  if reaper.APIExists and reaper.APIExists('ImGui_CreateContext') then
    return true
  end
  return false
end

-- Each language code → its Unicode script, to pick the right Noto font.
local _LANG_TO_SCRIPT = {
  hi = "Devanagari", ne = "Devanagari", mr = "Devanagari",
  bn = "Bengali", ta = "Tamil", te = "Telugu",
  kn = "Kannada", ml = "Malayalam", gu = "Gujarati",
  pa = "Gurmukhi",
  -- v0.15.4: Assamese and Odia were missing, so both fell through to the
  -- Devanagari default and their log text rendered as empty boxes.
  as = "Bengali", ["or"] = "Oriya",
}

-- Attach a font that covers the configured DUB_LANGUAGE script so Indic log
-- lines render with proper glyphs. Falls back to the default font.
-- 0.15.20: *script* picks the font (default: the one for DUB_LANGUAGE), so
-- the window can follow a language change instead of keeping the font of
-- whatever language was set at launch (Bangla showed as boxes after
-- switching from Nepali). Prefers CreateFontFromFile: since ReaImGui 0.10
-- CreateFont takes a family name and a .ttf path there fails silently,
-- leaving no Indic font at all.
local function _attach_unicode_font(ctx, script)
  if not (reaper.ImGui_CreateFontFromFile or reaper.ImGui_CreateFont) then
    return nil
  end
  script = script or _LANG_TO_SCRIPT[DUB_LANGUAGE or ""] or "Devanagari"
  local paths = {}
  if reaper.GetOS():match("Win") then
    local local_fonts = (os.getenv("LOCALAPPDATA") or "")
                         :gsub("\\", "/") .. "/Microsoft/Windows/Fonts"
    paths[#paths+1] = local_fonts .. "/NotoSerif" .. script .. "-Regular.ttf"
    paths[#paths+1] = "C:/Windows/Fonts/NotoSerif" .. script .. "-Regular.ttf"
    paths[#paths+1] = local_fonts .. "/NotoSans"  .. script .. "-Regular.ttf"
    paths[#paths+1] = "C:/Windows/Fonts/NotoSans"  .. script .. "-Regular.ttf"
    paths[#paths+1] = "C:/Windows/Fonts/Nirmala.ttf"   -- all-Indic system font
    paths[#paths+1] = "C:/Windows/Fonts/NirmalaB.ttf"
    paths[#paths+1] = "C:/Windows/Fonts/segoeui.ttf"
  else
    paths = {
      '/Library/Fonts/NotoSerif'..script..'-Regular.ttf',
      '/Library/Fonts/NotoSans'..script..'-Regular.ttf',
      '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
      '/Library/Fonts/Arial Unicode.ttf',
    }
    -- The system font for this script (macOS ships one per script).
    local sys = ({ Bengali = 'Bangla Sangam MN.ttc',
                   Devanagari = 'Devanagari Sangam MN.ttc',
                   Tamil = 'Tamil Sangam MN.ttc', Telugu = 'Telugu Sangam MN.ttc',
                   Kannada = 'Kannada Sangam MN.ttc',
                   Malayalam = 'Malayalam Sangam MN.ttc',
                   Gujarati = 'Gujarati Sangam MN.ttc',
                   Gurmukhi = 'Gurmukhi Sangam MN.ttc',
                   Oriya = 'Oriya Sangam MN.ttc' })[script]
    if sys then
      table.insert(paths, 3, '/System/Library/Fonts/Supplemental/' .. sys)
    end
  end
  for _, p in ipairs(paths) do
    local fh = io.open(p, 'rb')
    if fh then
      fh:close()
      local ok, font
      if reaper.ImGui_CreateFontFromFile then
        ok, font = pcall(reaper.ImGui_CreateFontFromFile, p, 0, 0)
      else
        ok, font = pcall(reaper.ImGui_CreateFont, p, 16)
      end
      if ok and font then
        if pcall(reaper.ImGui_Attach, ctx, font) then
          log_append("[font] loaded " .. p)
          return font
        end
      end
    end
  end
  log_append("[font] no Indic font found; default font will be used")
  return nil
end

-- Open a file/URL with the OS default handler.
local function open_path(path)
  if reaper.CF_ShellExecute then reaper.CF_ShellExecute(path)
  elseif reaper.GetOS():match('Win') then os.execute('start "" "' .. path .. '"')
  elseif reaper.GetOS():match('OSX') or reaper.GetOS():match('macOS') then
    os.execute('open "' .. path .. '"')
  else os.execute('xdg-open "' .. path .. '"') end
end
local function open_url(url) open_path(url) end

-- Try to install ReaImGui via ReaPack's Lua API (when ReaPack is present).
-- ReaPack has no public "silently install one package" call — the closest we
-- can do without pulling the entire ReaTeam repo is: add the repo, refresh its
-- index, then open Browse Packages pre-filtered to ReaImGui so the user only
-- has to click Install → Apply → restart. Returns true if that flow ran.
local REAIMGUI_REPO_URL = "https://github.com/ReaTeam/Extensions/raw/master/index.xml"
local function try_reapack_install()
  if not (reaper.APIExists and reaper.APIExists('ReaPack_AddSetRepository')) then
    return false
  end
  -- Add (or re-enable) the ReaTeam Extensions repo. Signature:
  --   ReaPack_AddSetRepository(name, url, enable, autoInstall)  -> bool, error
  -- autoInstall: 0=manual, 1=when synchronizing, 2=obey user setting.
  -- Per the ReaPack API docs: "usually set to 2". Anything else (e.g. -1)
  -- fails with "invalid value for autoInstall".
  local ok, err = reaper.ReaPack_AddSetRepository(
    'ReaTeam Extensions', REAIMGUI_REPO_URL, true, 2)
  if not ok then
    reaper.ShowMessageBox(
      "Could not add the ReaImGui repository automatically:\n" ..
      tostring(err) .. "\n\nFalling back to manual steps.",
      "ReaPack", 0)
    return false
  end
  -- Persist the repo change and refresh its index so the package shows up.
  if reaper.APIExists('ReaPack_ProcessQueue') then
    pcall(reaper.ReaPack_ProcessQueue, true)
  end
  -- Open the package browser filtered to ReaImGui for the final click.
  if reaper.APIExists('ReaPack_BrowsePackages') then
    pcall(reaper.ReaPack_BrowsePackages, 'ReaImGui')
  end
  reaper.ShowMessageBox(
    "The ReaImGui repository was added and the package browser opened.\n\n" ..
    "Finish the install:\n" ..
    "  1. Right-click 'ReaImGui: ReaScript binding for Dear ImGui'.\n" ..
    "  2. Choose Install, then click Apply.\n" ..
    "  3. Restart REAPER and run this script again.",
    "Almost done", 0)
  return true
end

-- Pick the ReaPack release asset matching this REAPER build. reaper.GetOS()
-- is the authoritative architecture signal — it returns exactly one of
-- "Win64"/"Win32"/"macOS-arm64"/"OSX64"/"OSX"(or "OSX32")/"linux-x86_64"/
-- "linux-aarch64"/"linux-armv7l"/"linux-i686". We branch on that, not on the
-- looser GetAppVersion() string. Returns nil for anything we can't map, so the
-- caller shows manual steps instead of downloading a binary that won't load.
local function _reapack_asset()
  local os_str = reaper.GetOS() or ""
  local v = (reaper.GetAppVersion() or ""):lower()
  if os_str == "Win64" then
    -- Native Windows-on-ARM REAPER carries arm64 in the version string; the
    -- overwhelming majority of Win64 users are x64 (and x64 also runs under
    -- Windows' x64-on-ARM emulation), so x64.dll is the safe default.
    if v:match("arm64") then return "reaper_reapack-arm64ec.dll" end
    return "reaper_reapack-x64.dll"
  elseif os_str == "Win32" then
    return "reaper_reapack-x86.dll"
  elseif os_str == "macOS-arm64" then
    return "reaper_reapack-arm64.dylib"
  elseif os_str == "OSX64" then
    return "reaper_reapack-x86_64.dylib"
  elseif os_str:match("^OSX") then      -- 32-bit macOS (OSX / OSX32)
    return "reaper_reapack-i386.dylib"
  elseif os_str == "linux-x86_64" then
    return "reaper_reapack-x86_64.so"
  elseif os_str == "linux-aarch64" then
    return "reaper_reapack-aarch64.so"
  elseif os_str == "linux-armv7l" then
    return "reaper_reapack-armv7l.so"
  elseif os_str == "linux-i686" then
    return "reaper_reapack-i686.so"
  end
  return nil                            -- unknown OS/arch → manual install
end

-- ReaPack itself is missing: download its extension binary straight into
-- REAPER's UserPlugins folder with curl (bundled on Windows 10+/macOS).
-- After a REAPER restart, ReaPack is live and try_reapack_install() can take
-- over. Returns true if the download succeeded.
local function try_reapack_bootstrap()
  local asset = _reapack_asset()
  if not asset or not reaper.ExecProcess then return false end
  local res = reaper.GetResourcePath()
  local sep = package.config:sub(1, 1)
  local dir = res .. sep .. "UserPlugins"
  reaper.RecursiveCreateDirectory(dir, 0)
  local dest = dir .. sep .. asset
  local url  = "https://github.com/cfillion/reapack/releases/latest/download/" .. asset
  -- Full path on macOS/Linux — ExecProcess may not search a login-shell PATH.
  local curl = reaper.GetOS():match("Win") and "curl.exe" or "/usr/bin/curl"
  local ret = reaper.ExecProcess(
    curl .. ' -fsSL --retry 2 -o "' .. dest .. '" "' .. url .. '"', 120000)
  local code = ret and ret:match("^(%-?%d+)")
  -- Sanity: exit 0 and a plausibly-sized binary (assets are ~2 MB).
  local f = io.open(dest, "rb")
  local size = 0
  if f then size = f:seek("end") or 0; f:close() end
  if code ~= "0" or size < 500000 then
    os.remove(dest)
    return false
  end
  return true
end

-- Combo helper: items as a table, returns (changed, new_value).
local function _ui_combo(ctx, label, current, items)
  local idx = 0
  for i, v in ipairs(items) do if v == current then idx = i - 1 break end end
  local rv, new_idx = reaper.ImGui_Combo(ctx, label, idx, table.concat(items, "\0") .. "\0")
  if rv then return true, items[new_idx + 1] end
  return false, current
end

-- Colored banner across the top of the window.
local function _ui_render_banner(ctx)
  if not _ui_banner then return end
  local color
  if     _ui_banner.kind == "error" then color = 0xFF5555FF
  elseif _ui_banner.kind == "warn"  then color = 0xFFCC55FF
  else                                   color = 0x55AAFFFF end
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_ChildBg(), 0x22222266)
  if reaper.ImGui_BeginChild(ctx, '##banner', -1, 48, _child_border_flag()) then
    reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), color)
    reaper.ImGui_TextWrapped(ctx, _ui_banner.text)
    reaper.ImGui_PopStyleColor(ctx)
    reaper.ImGui_EndChild(ctx)
  end
  reaper.ImGui_PopStyleColor(ctx)
  if reaper.ImGui_SmallButton(ctx, 'Dismiss##bn') then _ui_banner = nil end
  reaper.ImGui_Separator(ctx)
end

local function _spinner_glyph()
  local frames = { '|','/','-','\\' }
  return frames[math.floor(os.clock() * 8) % #frames + 1]
end

-- Cancel a running sync by killing the worker PID that run_sync.py published.
-- Dir is resolved inline (get_script_dir is defined later in the file).
local function cancel_python()
  if _ui_cancelled then return end
  _ui_cancelled = true
  local info = debug.getinfo(1, 'S')
  local src  = info.source:match('@(.+)') or ''
  local dir  = src:match('(.+)[/\\]') or '.'
  local f = io.open(dir .. '/sync_python_pid.txt', 'r')
  if not f then return end
  local pid = (f:read('*a') or ''):match('(%d+)')
  f:close()
  if not pid then return end
  if reaper.GetOS():match('Win') then
    -- /T kills the whole tree (run_sync.py's child matcher included).
    os.execute(string.format('taskkill /F /T /PID %s > nul 2>&1', pid))
  else
    os.execute(string.format('kill -9 %s 2>/dev/null', pid))
  end
end


-- ═══════════════════════════════════════════════════════════
-- UTILITY FUNCTIONS
-- ═══════════════════════════════════════════════════════════

local function log(msg)
  if not EMBED then reaper.ShowConsoleMsg(msg .. "\n") end
  log_append(msg)   -- mirror into the GUI Logs tab
end

local function find_track_by_name(name)
  for i = 0, reaper.CountTracks(0) - 1 do
    local t = reaper.GetTrack(0, i)
    local _, tname = reaper.GetTrackName(t)
    if tname == name then return t end
  end
  return nil
end

local function find_or_create_track(name)
  local t = find_track_by_name(name)
  if t then return t end
  local idx = reaper.CountTracks(0)
  reaper.InsertTrackAtIndex(idx, true)
  t = reaper.GetTrack(0, idx)
  reaper.GetSetMediaTrackInfo_String(t, "P_NAME", name, true)
  return t
end

-- Returns items sorted by timeline position.
-- Each entry: { item, pos, len, seq }
-- seq = 1-based sequential number in sorted order (used as ID in Python)
local function get_items_sorted(track)
  local items = {}
  for i = 0, reaper.CountTrackMediaItems(track) - 1 do
    local item = reaper.GetTrackMediaItem(track, i)
    local pos  = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local len  = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    items[#items + 1] = { item = item, pos = pos, len = len }
  end
  table.sort(items, function(a, b) return a.pos < b.pos end)
  -- Assign sequential IDs AFTER sorting so they match Python output
  for i, v in ipairs(items) do v.seq = i end
  return items
end

-- Partial sync (0.15.23): "all" = both whole tracks; "selected" = only the Dub
-- clips selected in REAPER, against the English inside the time selection (when
-- nothing is marked, Python finds the English, starting under those clips). Never saved: a forgotten choice must
-- not quietly shrink the next run.
local SYNC_SCOPE = "all"

-- Cut both lists down to the chosen scope. Clips are numbered again, because
-- Python's ids are 1..n over exactly what it was sent.
-- Returns vo, dub, area ({a, b} or nil) — or nil, message.
local function scope_items(vo, dub)
  if SYNC_SCOPE ~= "selected" then return vo, dub, nil end
  local picked = {}
  for _, d in ipairs(dub) do
    if reaper.IsMediaItemSelected(d.item) then
      picked[#picked + 1] = { item = d.item, pos = d.pos, len = d.len,
                              seq = #picked + 1 }
    end
  end
  if #picked == 0 then
    return nil, 'No clip is selected on track "' .. TRACK_DUB_NAME ..
      '". Select the dub clips you want to sync, or choose "Everything".'
  end
  local a, b = reaper.GetSet_LoopTimeRange(false, false, 0, 0, false)
  if not a or b - a < 0.5 then return vo, picked, nil end
  local en = {}
  for _, v in ipairs(vo) do
    local from, to = v.pos, v.pos + v.len
    if v.len >= 20 then
      -- One long clip: send only the marked stretch (plus half a second, so
      -- a word on the edge is not cut). The clip in REAPER is not touched.
      from = math.max(from, a - 0.5)
      to   = math.min(to, b + 0.5)
    elseif (from + to) / 2 < a or (from + to) / 2 > b then
      to = from
    end
    if to - from > 0.05 then
      en[#en + 1] = { item = v.item, pos = from, len = to - from,
                      skip = from - v.pos, seq = #en + 1 }
    end
  end
  if #en == 0 then
    return nil, 'There is no English on track "' .. TRACK_VO_NAME ..
      '" inside the marked time. Mark the part these dub clips belong to.'
  end
  return en, picked, { a, b }
end

-- How many of the clips just synced sit on top of Dub clips that were not
-- part of this run (a partial sync never moves those).
local function count_overlaps(dub_items)
  local mine, track = {}, nil
  for _, d in ipairs(dub_items) do mine[d.item] = true end
  track = find_track_by_name(TRACK_DUB_NAME)
  if not track then return 0 end
  local all, n = get_items_sorted(track), 0
  for _, x in ipairs(all) do
    if mine[x.item] then
      for _, y in ipairs(all) do
        if not mine[y.item] and x.pos < y.pos + y.len - 0.02
           and y.pos < x.pos + x.len - 0.02 then
          n = n + 1
          break
        end
      end
    end
  end
  return n
end

-- "12 Dub clips (3:05) · English 40:00 – 43:00" for the setup screen.
-- Counted twice a second, not on every frame.
local _scope_text, _scope_at = "", 0
local function scope_summary()
  local now = reaper.time_precise()
  if now - _scope_at < 0.5 then return _scope_text end
  _scope_at = now
  local function mmss(t) return string.format("%d:%02d", t // 60, math.floor(t % 60)) end
  local tv, td = find_track_by_name(TRACK_VO_NAME), find_track_by_name(TRACK_DUB_NAME)
  if not tv or not td then _scope_text = "" return _scope_text end
  local en, dub, area = scope_items(get_items_sorted(tv), get_items_sorted(td))
  if not en then _scope_text = dub return _scope_text end
  local secs = 0
  for _, d in ipairs(dub) do secs = secs + d.len end
  _scope_text = string.format("%d Dub clips (%s)  ·  English: %s", #dub, mmss(secs),
    area and (mmss(area[1]) .. " – " .. mmss(area[2]))
    or "found automatically, starting under these clips. Keep them roughly under their English.")
  return _scope_text
end

local function get_script_dir()
  local info = debug.getinfo(1, "S")
  local src  = info.source:match("@(.+)") or ""
  return src:match("(.+)[/\\]") or "."
end

local function file_exists(path)
  local f = io.open(path, "r")
  if f then f:close(); return true end
  return false
end

local function read_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local c = f:read("*a"); f:close(); return c
end

-- v0.15.6: per-video run logs + the "How did this run go?" star card. Shared
-- with the dub panel (feedback_kit.lua next to this script). A missing or
-- broken kit must never stop a sync, so every use below is nil-guarded.
local FB = nil
do
  local ok, mod = pcall(dofile, get_script_dir() .. package.config:sub(1, 1)
                                 .. "feedback_kit.lua")
  if ok and type(mod) == "table" then FB = mod end
end
-- 0.15.13: the plain-English reason a failed run shows on screen (shared
-- with the dub panel). Missing/broken → nil, and the screen shows the raw
-- log as before.
local EX = nil
do
  local ok, mod = pcall(dofile, get_script_dir() .. package.config:sub(1, 1)
                                 .. "error_explain.lua")
  if ok and type(mod) == "table" then EX = mod end
end
-- 0.15.14+: the shared script editor (two views, wrapped box). nil when
-- the file is missing — the plain box below is used then.
local SK = nil
do
  local ok, mod = pcall(dofile, get_script_dir() .. package.config:sub(1, 1)
                                 .. "script_kit.lua")
  if ok and type(mod) == "table" then SK = mod end
end
local _ui_notes   = nil   -- warnings on a FINISHED run ("Finished, but …")
local _fb_card    = nil   -- created lazily (find_python is defined below)
local _fb_project = nil   -- REAPER project the running sync belongs to
local _fb_version = nil

-- FIX: GetMediaSourceFileName requires TWO arguments in Reaper's Lua API.
-- The second argument is a string buffer — pass "" and use the return value.
local function get_source_path(item)
  local take = reaper.GetActiveTake(item)
  if not take then return "" end
  local src = reaper.GetMediaItemTake_Source(take)
  if not src then return "" end
  local path = reaper.GetMediaSourceFileName(src, "")   -- ← BUG 1 fixed: added ""
  return path or ""
end

local function get_take_offset(item)
  local take = reaper.GetActiveTake(item)
  if not take then return 0 end
  return reaper.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS") or 0
end


-- ═══════════════════════════════════════════════════════════
-- AUTO-DETECT PYTHON + FIRST-TIME SETUP
-- ═══════════════════════════════════════════════════════════

local function _is_windows()
  return reaper.GetOS():match("Win") ~= nil
end

-- Resolve a Python *command* to a real interpreter path by RUNNING it.
-- io.open() resolves relative names against REAPER's cwd, never the PATH,
-- so bare names like "python" can only be validated by execution. This also
-- rejects the Microsoft Store placeholder alias that stock Windows 10/11
-- puts on the PATH: it opens fine as a file, but running it with arguments
-- just prints "Python was not found" and exits non-zero.
local function probe_python(cmd)
  if not reaper.ExecProcess then return nil end
  local ret = reaper.ExecProcess(
    cmd .. ' -c "import sys;print(sys.executable)"', 15000)
  if not ret then return nil end
  -- ExecProcess returns "<exit code>\n<output>".
  local code, out = ret:match("^(%-?%d+)[\r\n]+(.*)$")
  if code ~= "0" or not out then return nil end
  local path = out:match("^%s*([^\r\n]+)")
  if path then path = path:gsub("%s+$", "") end
  if path and path ~= "" and file_exists(path) then return path end
  return nil
end

-- Set by find_python() when the local venv exists on disk but its
-- interpreter no longer runs (its base Python was removed or upgraded).
-- start_sync_run() then routes to ensure_setup() for a rebuild instead of
-- silently running on a system interpreter.
local _venv_broken = false

-- Returns the first working python path among the candidates, or nil.
local function find_python()
  local script_dir = get_script_dir()
  _venv_broken = false

  -- 1. User-pinned override (loaded from settings.json) takes priority.
  if PYTHON_CMD ~= "" then
    if file_exists(PYTHON_CMD) then return PYTHON_CMD end
    -- A bare command name ("python", "py", "py -3") can't be checked with
    -- io.open — resolve it against the PATH by executing it. A value with a
    -- space is a command plus args: pass it raw, not quoted as one token.
    if not PYTHON_CMD:find("[/\\]") then
      local probe_cmd = PYTHON_CMD:find("%s") and PYTHON_CMD
                        or ('"' .. PYTHON_CMD .. '"')
      local resolved = probe_python(probe_cmd)
      if resolved then return resolved end
    end
  end

  local sep = _is_windows() and "\\" or "/"
  local bin = _is_windows() and "Scripts\\python.exe" or "bin/python3"

  -- 2. Local venv next to this script — what setup.bat / setup.sh create.
  -- A venv whose base Python was uninstalled or upgraded still has its
  -- interpreter on disk but cannot run — probe by EXECUTING it, not just
  -- io.open (on old REAPER builds without ExecProcess, keep the old
  -- existence check).
  local local_venv = script_dir .. sep .. "venv" .. sep .. bin
  if file_exists(local_venv) then
    if not reaper.ExecProcess or probe_python('"' .. local_venv .. '"') then
      return local_venv
    end
    _venv_broken = true
  end

  -- 3. Common system installs (fallback when the venv is missing — the thin
  --    client needs only the standard library, so any Python 3 works).
  if _is_windows() then
    -- No fixed install path on Windows: resolve via the PATH by execution.
    -- "py -3" is the official launcher and exists even when python.exe is
    -- only the Store stub; sys.executable gives the real interpreter path.
    for _, c in ipairs({ 'py -3', 'python', 'python3' }) do
      local resolved = probe_python(c)
      if resolved then return resolved end
    end
  else
    local candidates = {
      "/opt/homebrew/bin/python3",         -- Apple Silicon Homebrew
      "/usr/local/bin/python3",            -- Intel Homebrew
      "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
      "/opt/homebrew/Cellar/python@3.13/3.13.12_1/bin/python3.13",
      "/usr/bin/python3",                  -- system
    }
    for _, c in ipairs(candidates) do
      if file_exists(c) then return c end
    end
  end

  return nil
end

-- Open a setup/update script in a visible terminal WITHOUT relying on macOS
-- AppleEvents. The old `osascript -e 'tell application "Terminal"...'` route
-- needs Automation permission (REAPER → Terminal); when that was never
-- granted — or was denied — the call fails SILENTLY and the button looks
-- dead. That was the #1 "Update/Setup does nothing" report on macOS.
--   macOS: write a .command wrapper to the temp dir and `open` it. `open`
--          needs no special permission, and a locally-written file carries
--          no Gatekeeper quarantine, so it just runs in Terminal.
--   Windows: `start "" "<script>"` runs the .bat in a NEW console that stays
--          up (our .bat scripts end with `pause`). Empty title so a path
--          with spaces (…/fast syncs/…) is treated as the program, not the
--          window title. This replaces the fragile nested-quote `cmd /k`.
-- Returns the shell command actually run (shown as a manual fallback).
local function _spawn_terminal_script(script_path, extra_args)
  extra_args = (extra_args and extra_args ~= "") and (" " .. extra_args) or ""
  if _is_windows() then
    local cmd = 'start "" "' .. script_path .. '"' .. extra_args
    os.execute(cmd)
    return cmd
  end
  local osname = reaper.GetOS() or ""
  local opener = (osname:match("OSX") or osname:match("[Mm]ac")) and "open"
                 or "xdg-open"
  local tmp = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "")
  local tag = (script_path:match("([^/\\]+)$") or "run"):gsub("[^%w%-_.]", "_")
  local wrapper = tmp .. "/fs_" .. tag .. ".command"
  local dir = script_path:match("^(.*)[/\\][^/\\]*$") or "."
  local f = io.open(wrapper, "wb")
  if f then
    f:write("#!/bin/bash\n")
    f:write('cd "' .. dir .. '"\n')
    f:write('bash "' .. script_path .. '"' .. extra_args .. "\n")
    f:write('status=$?\n')
    f:write('echo; echo "[Finished (exit $status) — press Return to close.]"; read _\n')
    f:close()
    os.execute('chmod +x "' .. wrapper .. '"')
    os.execute(opener .. ' "' .. wrapper .. '"')
    return opener .. ' "' .. wrapper .. '"'
  end
  -- Fallback: open the script directly (may open in an editor on some setups).
  os.execute(opener .. ' "' .. script_path .. '"')
  return opener .. ' "' .. script_path .. '"'
end

-- Run setup.sh if the local venv is missing (first-time install for a new user).
local function ensure_setup()
  local script_dir = get_script_dir()
  local venv_py    = script_dir .. (_is_windows() and "\\venv\\Scripts\\python.exe"
                                                  or "/venv/bin/python3")
  -- Healthy = exists AND runs. A venv whose base Python was removed or
  -- upgraded still has its interpreter on disk but cannot run; setup
  -- deletes and rebuilds it.
  local venv_exists = file_exists(venv_py)
  if venv_exists and (not reaper.ExecProcess
                      or probe_python('"' .. venv_py .. '"')) then
    return true
  end

  local choice = reaper.MB(
    (venv_exists
      and ("The Python virtualenv is broken — its Python was removed or " ..
           "upgraded.\n\nI'll rebuild it in:\n  ")
      or  ("First-time setup — Python virtualenv not found.\n\n" ..
           "I'll create one in:\n  ")) .. script_dir .. "/venv\n\n" ..
    "and install the required Python packages.\n\n" ..
    "Continue?",
    "Auto Sync Pipeline — Setup", 1)
  if choice ~= 1 then return false end

  local setup = script_dir .. (_is_windows() and "\\setup.bat" or "/setup.sh")
  if not file_exists(setup) then
    reaper.MB("Setup script missing — run it manually:\n\n  " ..
              (_is_windows() and ("double-click setup.bat in:\n  " .. script_dir)
                              or ('cd "' .. script_dir .. '"\n  bash setup.sh')),
              "Setup script not found", 0)
    return false
  end
  -- Rebuild --direct installs the same way (setup writes the .direct-mode marker).
  local direct = file_exists(script_dir .. (_is_windows() and "\\.direct-mode"
                                                            or "/.direct-mode"))
  local cmd = _spawn_terminal_script(setup, direct and "--direct" or "")
  reaper.MB("Setup is opening in a new terminal window.\n\n" ..
            "When it says 'Setup complete', close it and run this script " ..
            "again.\n\nIf no window appeared, run this manually:\n  " .. cmd,
            "Setup running", 0)
  return false
end

-- Launch update.bat / update.sh in a terminal window. Pulls the latest
-- version (git) or downloads the latest ZIP from GitHub, then refreshes the
-- venv. User re-runs the script after.
local function run_updater()
  local script_dir = get_script_dir()
  local updater = script_dir .. (_is_windows() and "\\update.bat" or "/update.sh")
  if not file_exists(updater) then
    reaper.MB((_is_windows() and "update.bat" or "update.sh") ..
              " is missing from:\n  " .. script_dir ..
              "\n\nRe-download the project from GitHub to update.",
              "Updater not found", 0)
    return
  end
  local cmd = _spawn_terminal_script(updater)
  reaper.MB("The updater is opening in a separate terminal window.\n\n" ..
            "When it says 'Update complete', close it and run the script " ..
            "again to load the new version.\n\nIf no window appeared, run " ..
            "this manually:\n  " .. cmd,
            "Updating", 0)
end


-- ═══════════════════════════════════════════════════════════
-- BUILD CONFIG JSON  (written to disk, read by Python)
-- ═══════════════════════════════════════════════════════════

local function esc(s)
  -- Escape a string for JSON
  s = tostring(s)
  s = s:gsub('\\', '\\\\')
  s = s:gsub('"',  '\\"')
  s = s:gsub('\n', '\\n')
  s = s:gsub('\r', '\\r')
  s = s:gsub('\t', '\\t')
  return s
end

local function build_item_json(id, pos, dur, wav_path, take_offset)
  return string.format(
    '{"id":%d,"position":%.6f,"duration":%.6f,"wav_path":"%s","take_offset":%.6f}',
    id, pos, dur, esc(wav_path), take_offset
  )
end

local function write_config(en_items, dub_items, results_path)
  local script_dir  = get_script_dir()
  local config_path = script_dir .. "/sync_config.json"

  local lines = {}
  lines[#lines+1] = '{'
  lines[#lines+1] = string.format('  "output_path": "%s",', esc(results_path))

  -- Optional dubbing-script content. We pass it inline as script_text so
  -- the user doesn't need to type a file path in the dialog.
  if SCRIPT_TEXT and SCRIPT_TEXT ~= "" then
    -- Voice tags ([calm]…) mean nothing to the matcher — send the words.
    local words = SK and SK.tags_strip(SCRIPT_TEXT) or SCRIPT_TEXT
    lines[#lines+1] = string.format('  "script_text": "%s",', esc(words))
  end

  -- EN items array
  lines[#lines+1] = '  "en_items": ['
  for i, v in ipairs(en_items) do
    local comma = (i < #en_items) and "," or ""
    lines[#lines+1] = "    " ..
      build_item_json(v.seq, v.pos, v.len,
                      get_source_path(v.item),
                      get_take_offset(v.item) + (v.skip or 0)) .. comma
  end
  lines[#lines+1] = '  ],'

  -- Dub items array
  lines[#lines+1] = '  "dub_items": ['
  for i, v in ipairs(dub_items) do
    local comma = (i < #dub_items) and "," or ""
    lines[#lines+1] = "    " ..
      build_item_json(v.seq, v.pos, v.len,
                      get_source_path(v.item),
                      get_take_offset(v.item)) .. comma
  end
  lines[#lines+1] = '  ]'
  lines[#lines+1] = '}'

  local f = io.open(config_path, "w")
  if not f then
    reaper.ShowMessageBox("Cannot write config to:\n" .. config_path, "Error", 0)
    return nil
  end
  f:write(table.concat(lines, "\n"))
  f:close()
  return config_path
end


-- ═══════════════════════════════════════════════════════════
-- RUN PYTHON MATCHER (non-blocking with live console output)
-- ═══════════════════════════════════════════════════════════

local function build_python_cmd(config_path)
  local script_dir  = get_script_dir()
  local matcher     = script_dir .. "/sync_matcher.py"
  local log_path    = script_dir .. "/sync_python_log.txt"
  local pid_path    = script_dir .. "/sync_python_pid.txt"
  local done_path   = script_dir .. "/sync_python_done.txt"

  if not file_exists(matcher) then
    reaper.ShowMessageBox(
      "sync_matcher.py not found at:\n" .. matcher ..
      "\n\nMake sure it is in the SAME folder as this Lua script.",
      "File not found", 0)
    return nil
  end

  -- Cross-platform launch via run_sync.py.
  --
  -- run_sync.py reads the provider keys + Vertex path + server proxy settings
  -- from sync_pipeline_settings.json (already saved by the dialog), sets the
  -- SYNC_* environment for the worker, redirects output to the log file, and
  -- writes the exit code to the done file. Doing this in Python means the
  -- launch command has NO POSIX-only `VAR=val cmd` env prefix and NO bash-only
  -- `( ... ; echo $? > done ) &` wrapper — both of which failed on Windows.
  -- Secrets never appear on the command line either (so they can't leak via
  -- the process list).
  local launcher = script_dir .. "/run_sync.py"
  if not file_exists(launcher) then
    reaper.ShowMessageBox(
      "run_sync.py not found at:\n" .. launcher ..
      "\n\nMake sure it is in the SAME folder as this Lua script.",
      "File not found", 0)
    return nil
  end

  local cmd
  if _is_windows() then
    -- Plain quoted command line — launched via reaper.ExecProcess(cmd, -2),
    -- which uses CreateProcess directly (no cmd.exe, no console window).
    -- The old `os.execute('start "" /b ...')` route spawned a visible
    -- console that python.exe INHERITED, so a black window sat on screen
    -- for the entire multi-minute run.
    cmd = string.format(
      '"%s" "%s" "%s" --language %s --mode %s --asr %s',
      PYTHON_CMD, launcher, script_dir,
      DUB_LANGUAGE, MATCH_MODE, ASR_PROVIDER
    )
  else
    -- Trailing & backgrounds the launcher; it manages the log + done files.
    cmd = string.format(
      '"%s" "%s" "%s" --language %s --mode %s --asr %s >/dev/null 2>&1 &',
      PYTHON_CMD, launcher, script_dir,
      DUB_LANGUAGE, MATCH_MODE, ASR_PROVIDER
    )
  end

  return cmd, log_path, done_path
end


-- ═══════════════════════════════════════════════════════════
-- PARSE RESULTS AND MOVE ITEMS
-- ═══════════════════════════════════════════════════════════

local function apply_results(results_path, dub_items)
  local content = read_file(results_path)
  if not content then
    reaper.ShowMessageBox(
      "Results file not found:\n" .. results_path ..
      "\n\nThe Python matcher may have failed or produced no output.",
      "Missing results", 0)
    return 0, 0
  end

  -- Parse results line by line
  -- Each result block in JSON looks like:
  --   { "dub_id": N, "status": "matched", "new_position": X.XXX, ... }
  local results_data = {}
  local cur = nil

  for line in (content .. "\n"):gmatch("([^\n]*)\n") do
    local dub_id = line:match('"dub_id"%s*:%s*(%d+)')
    if dub_id then
      cur = { dub_id = tonumber(dub_id) }
      results_data[#results_data + 1] = cur
    end
    if cur then
      local status  = line:match('"status"%s*:%s*"([^"]+)"')
      local new_pos = line:match('"new_position"%s*:%s*(%-?[%d%.]+)')
      if status  then cur.status      = status            end
      if new_pos then cur.new_position = tonumber(new_pos) end
    end
  end

  -- FIX BUG 2: Build lookup keyed on seq (1-based sorted position),
  -- which is exactly what Python uses as dub_id.
  local dub_lookup = {}
  for _, d in ipairs(dub_items) do
    dub_lookup[d.seq] = d        -- seq == the id Python was given
  end

  local unsync_track  = nil
  local moved         = 0
  local unmatched_cnt = 0

  for _, r in ipairs(results_data) do
    local d = dub_lookup[r.dub_id]
    if not d then
      log(string.format("  [WARN] No item found for dub_id=%d", r.dub_id))
      goto continue
    end

    if r.status == "matched" and r.new_position then
      reaper.SetMediaItemInfo_Value(d.item, "D_POSITION", r.new_position)
      moved = moved + 1
      log(string.format("  MOVED  dub[%d] → %.3fs", r.dub_id, r.new_position))

    elseif r.status == "unmatched" then
      if not unsync_track then
        unsync_track = find_or_create_track(TRACK_UNSYNC)
      end
      -- Use the Python-computed new_position (beside previous DUB in
      -- chronological order). Fall back to the clip's original position
      -- if new_position is absent (e.g. older results file).
      local place_pos
      if r.new_position then
        place_pos = r.new_position
      else
        place_pos = reaper.GetMediaItemInfo_Value(d.item, "D_POSITION")
      end
      reaper.MoveMediaItemToTrack(d.item, unsync_track)
      reaper.SetMediaItemInfo_Value(d.item, "D_POSITION", place_pos)
      unmatched_cnt = unmatched_cnt + 1
      log(string.format("  UNSYNC dub[%d] at %.3fs", r.dub_id, place_pos))

    elseif r.status == "missing_file" then
      if not unsync_track then
        unsync_track = find_or_create_track(TRACK_UNSYNC)
      end
      local orig = reaper.GetMediaItemInfo_Value(d.item, "D_POSITION")
      reaper.MoveMediaItemToTrack(d.item, unsync_track)
      reaper.SetMediaItemInfo_Value(d.item, "D_POSITION", orig)
      unmatched_cnt = unmatched_cnt + 1
      log(string.format("  MISSING dub[%d] (audio file not found, moved to unsync)", r.dub_id))
    end

    ::continue::
  end

  return moved, unmatched_cnt
end


-- ═══════════════════════════════════════════════════════════
-- READ SUMMARY FROM RESULTS JSON
-- ═══════════════════════════════════════════════════════════

-- v0.15.4: pull the worker's problem list out of the results JSON.
-- The worker writes them as flat strings precisely so this stays a gmatch
-- over one bracketed block rather than real JSON parsing.
local function read_problems(content)
  local out = {}
  local block = content:match('"problems"%s*:%s*%[(.-)%]')
  if not block then return out end
  for entry in block:gmatch('"(.-)"') do
    local sev, code, msg = entry:match("^([A-Z]+)|([A-Z_]+)|(.*)$")
    if sev then
      out[#out + 1] = { severity = sev, code = code, message = msg }
    end
  end
  return out
end


local function read_summary(results_path)
  local c = read_file(results_path)
  if not c then return nil end
  return {
    total_en  = c:match('"total_en"%s*:%s*(%d+)')  or "?",
    total_dub = c:match('"total_dub"%s*:%s*(%d+)') or "?",
    matched   = c:match('"matched"%s*:%s*(%d+)')   or "?",
    unmatched = c:match('"unmatched"%s*:%s*(%d+)') or "?",
    model     = c:match('"model"%s*:%s*"([^"]+)"') or "?",
    language  = c:match('"language"%s*:%s*"([^"]+)"') or "?",
    backend   = c:match('"backend"%s*:%s*"([^"]+)"') or "?",
    -- v0.15.4: worker-reported problems, flat "SEVERITY|CODE|message"
    -- strings inside a "problems": [ ... ] array. Absent in older result
    -- files, which is why this is a separate, failure-tolerant pass.
    problems  = read_problems(c),
  }
end


-- ═══════════════════════════════════════════════════════════
-- UI RENDERERS — one window, four phases (setup/running/success/failure)
-- ═══════════════════════════════════════════════════════════

-- ─── Setup phase ──────────────────────────────────────────
local function ui_phase_setup(ctx, on_start, on_cancel)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_ItemSpacing(),    10.0, 10.0)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameRounding(),   6.0)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FramePadding(),    8.0, 6.0)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_GrabRounding(),    6.0)

  -- Hero header: gradient accent bar + title + tagline. Standalone only —
  -- embedded in the dub panel (v0.10) the window already has a header row and
  -- a tab saying "Sync", so a second 22px title just pushed the first control
  -- below the fold.
  if not EMBED then
    reaper.ImGui_Dummy(ctx, 0, 4)
    if reaper.ImGui_GetWindowDrawList and reaper.ImGui_DrawList_AddRectFilledMultiColor then
      local dl = reaper.ImGui_GetWindowDrawList(ctx)
      local cx, cy = reaper.ImGui_GetCursorScreenPos(ctx)
      local cw = reaper.ImGui_GetContentRegionAvail(ctx)
      pcall(reaper.ImGui_DrawList_AddRectFilledMultiColor, dl,
        cx, cy, cx + cw, cy + 3,
        0x55AAFFFF, 0x9966FFFF, 0x9966FFFF, 0x55AAFFFF)
    end
    reaper.ImGui_Dummy(ctx, 0, 6)

    reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0xFFFFFFFF)
    if _ui_font then pcall(reaper.ImGui_PushFont, ctx, _ui_font, 22) end
    reaper.ImGui_Text(ctx, 'Auto Sync Pipeline')
    if _ui_font then pcall(reaper.ImGui_PopFont, ctx) end
    reaper.ImGui_PopStyleColor(ctx)
  end

  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x8899AAFF)
  reaper.ImGui_Text(ctx, 'Collect  →  AI match  →  Place items on the timeline')
  reaper.ImGui_PopStyleColor(ctx)

  reaper.ImGui_Dummy(ctx, 0, 8)
  _ui_render_banner(ctx)

  if _ui_setup_card then
    reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_ChildBg(), 0x223344AA)
    if reaper.ImGui_BeginChild(ctx, '##setupcard', -1, 120, _child_border_flag()) then
      reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0xFFEE88FF)
      reaper.ImGui_TextWrapped(ctx, _ui_setup_card)
      reaper.ImGui_PopStyleColor(ctx)
      reaper.ImGui_EndChild(ctx)
    end
    reaper.ImGui_PopStyleColor(ctx)
    if reaper.ImGui_Button(ctx, 'OK, dismiss') then _ui_setup_card = nil end
    reaper.ImGui_Dummy(ctx, 0, 4)
  end

  local function _f_exists(p)
    local h = io.open(p, 'r')
    if h then h:close(); return true end
    return false
  end
  local _info = debug.getinfo(1, 'S')
  local _src  = _info.source:match('@(.+)') or ''
  local _sdir = _src:match('(.+)[/\\]') or '.'
  local has_vertex_file = _f_exists(_sdir .. '/vertex_key.json') or
                          (VERTEX_KEY_PATH ~= '' and _f_exists(VERTEX_KEY_PATH))
  local server_mode = (CONN_MODE == 'server')

  local function _status_dot(filled, optional)
    local ww = reaper.ImGui_GetWindowWidth(ctx)
    reaper.ImGui_SameLine(ctx, ww - 38)
    local col, sym
    if filled then col, sym = 0x55DD77FF, '●'
    elseif optional then col, sym = 0x666677FF, '○'
    else col, sym = 0xFFAA55FF, '●' end
    reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), col)
    reaper.ImGui_Text(ctx, sym)
    reaper.ImGui_PopStyleColor(ctx)
  end

  local pw_flags = (_ui_show_keys and 0) or
                   (reaper.ImGui_InputTextFlags_Password and reaper.ImGui_InputTextFlags_Password() or 0)

  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Header(),        0x2A3344FF)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_HeaderHovered(), 0x3A4A66FF)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_HeaderActive(),  0x4A5A77FF)

  -- ── Section: Tracks ───────────────────────────────────
  -- v0.10: embedded, this is the ONLY section left, so it renders bare — a
  -- collapsing header around the one thing a tab contains is just a lid.
  local tracks_filled = (TRACK_VO_NAME ~= '' and TRACK_DUB_NAME ~= '')
  local tracks_open = EMBED
  if not EMBED then
    tracks_open = reaper.ImGui_CollapsingHeader(ctx, '  Tracks & Mode')
    _status_dot(tracks_filled, false)
  end
  if tracks_open then
    if not EMBED then reaper.ImGui_Indent(ctx, 12) end
    local rv
    reaper.ImGui_Text(ctx, 'VO track')
    reaper.ImGui_SameLine(ctx, 104)
    reaper.ImGui_SetNextItemWidth(ctx, 240)
    rv, TRACK_VO_NAME  = reaper.ImGui_InputText(ctx, '##votrk', TRACK_VO_NAME  or '')
    reaper.ImGui_Text(ctx, 'Dub track')
    reaper.ImGui_SameLine(ctx, 104)
    reaper.ImGui_SetNextItemWidth(ctx, 240)
    rv, TRACK_DUB_NAME = reaper.ImGui_InputText(ctx, '##dubtrk', TRACK_DUB_NAME or '')
    reaper.ImGui_Text(ctx, 'Language')
    reaper.ImGui_SameLine(ctx, 104)
    reaper.ImGui_SetNextItemWidth(ctx, 120)
    _, DUB_LANGUAGE = _ui_combo(ctx, '##dublang', DUB_LANGUAGE,
        { 'hi','ne','ta','te','bn','mr','gu','kn','ml','pa' })
    -- Partial sync (0.15.23)
    reaper.ImGui_Text(ctx, 'Sync')
    reaper.ImGui_SameLine(ctx, 104)
    if reaper.ImGui_RadioButton(ctx, 'Everything', SYNC_SCOPE ~= "selected") then
      SYNC_SCOPE = "all"
    end
    reaper.ImGui_SameLine(ctx)
    if reaper.ImGui_RadioButton(ctx, 'Only selected Dub clips', SYNC_SCOPE == "selected") then
      SYNC_SCOPE, _scope_at = "selected", 0
    end
    if SYNC_SCOPE == "selected" then
      reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x8899AAFF)
      reaper.ImGui_TextWrapped(ctx, scope_summary())
      reaper.ImGui_PopStyleColor(ctx)
    end
    -- Both AI steps are locked by design:
    --   Transcription (audio → text) = ElevenLabs, always.
    --   Matching (align dub to English) = Gemini semantic, fails hard (no
    --   duration/hybrid fallback).
    MATCH_MODE   = "gemini"
    ASR_PROVIDER = "elevenlabs"
    if not EMBED then
      reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x8899AAFF)
      reaper.ImGui_Text(ctx, 'Transcribe: ElevenLabs   ·   Match: Gemini (semantic, no fallback)')
      reaper.ImGui_PopStyleColor(ctx)
      reaper.ImGui_Unindent(ctx, 12)
    end
    reaper.ImGui_Dummy(ctx, 0, 4)
  end

  -- ── Section: Connection — the one place you pick how AI calls happen ──
  local CONN_LABELS = {
    'Server — route through my proxy',
    'Google AI Studio key (AIza…)',
    'Vertex — Google service-account JSON',
    'LiteLLM gateway (OpenAI-compatible URL)',
  }
  local CONN_VALUES = { 'server', 'studio', 'vertex', 'gateway' }
  local function _conn_idx(val)
    for i, v in ipairs(CONN_VALUES) do if v == val then return i end end
    return 3   -- default: vertex
  end

  -- Is the chosen mode fully configured? Drives the status dot + Start gate.
  local conn_ok
  if     CONN_MODE == 'server'  then conn_ok = (SERVER_URL ~= '' and API_TOKEN ~= '')
  elseif CONN_MODE == 'studio'  then conn_ok = (GEMINI_KEY ~= '')
  elseif CONN_MODE == 'vertex'  then conn_ok = (has_vertex_file or VERTEX_KEY_PATH ~= '')
  elseif CONN_MODE == 'gateway' then conn_ok = (GEMINI_BASE_URL ~= '' and GEMINI_KEY ~= '')
  else conn_ok = false end
  -- Transcription via ElevenLabs needs its own key (audio can't use the text
  -- matcher/gateway). In server mode the proxy supplies it.
  if not server_mode and ASR_PROVIDER == 'elevenlabs' and (ELEVENLABS_KEY or '') == '' then
    conn_ok = false
  end

  -- v0.10: embedded, there is NO connection section. The settings window owns
  -- every credential and writes them into this script's settings file, so the
  -- old read-only mirror was a whole collapsible section whose only content
  -- was a copy of values plus a note saying they live somewhere else. The
  -- mode is already applied by load_settings / reload_shared_credentials and
  -- again before a run; all that stays here is the Start gate below, which now
  -- names the settings window when something is missing.
  local conn_open = false
  if not EMBED then
    -- Open by default the first time — standalone, it's the primary setup.
    if reaper.ImGui_SetNextItemOpen then
      reaper.ImGui_SetNextItemOpen(ctx, true,
        reaper.ImGui_Cond_Once and reaper.ImGui_Cond_Once() or 0)
    end
    conn_open = reaper.ImGui_CollapsingHeader(ctx, '  Connection')
    _status_dot(conn_ok, false)
  end
  if conn_open then
    reaper.ImGui_Indent(ctx, 12)
    local rv

    local cur_label = CONN_LABELS[_conn_idx(CONN_MODE)]
    local changed, new_label = _ui_combo(ctx, 'Mode', cur_label, CONN_LABELS)
    if changed then
      for i, lbl in ipairs(CONN_LABELS) do
        if lbl == new_label then CONN_MODE = CONN_VALUES[i]; break end
      end
    end
    _apply_conn_mode()   -- sync API_BASE / GEMINI_BACKEND to the mode

    if CONN_MODE == 'server' then
      rv, SERVER_URL = reaper.ImGui_InputText(ctx, 'Server URL',   SERVER_URL or '')
      rv, API_TOKEN  = reaper.ImGui_InputText(ctx, 'Access token', API_TOKEN  or '', pw_flags)
      reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x8899AAFF)
      reaper.ImGui_TextWrapped(ctx, 'Every AI call goes through your server, which holds the real provider keys. Nothing secret lives on this machine — just the access token you were given. Best choice for people you share this with.')
      reaper.ImGui_PopStyleColor(ctx)
    else
      -- Direct modes share the Gemini model field.
      rv, GEMINI_MODEL = reaper.ImGui_InputText(ctx, 'Gemini model', GEMINI_MODEL or '')

      if CONN_MODE == 'studio' then
        rv, GEMINI_KEY = reaper.ImGui_InputText(ctx, 'Gemini key (AIza…)', GEMINI_KEY or '', pw_flags)
        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x8899AAFF)
        reaper.ImGui_TextWrapped(ctx, 'Google AI Studio key — starts with "AIza". Get one at aistudio.google.com/apikey.')
        reaper.ImGui_PopStyleColor(ctx)

      elseif CONN_MODE == 'vertex' then
        rv, VERTEX_KEY_PATH = reaper.ImGui_InputText(ctx, 'Vertex JSON path', VERTEX_KEY_PATH or '')
        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x8899AAFF)
        if has_vertex_file then
          reaper.ImGui_TextWrapped(ctx, 'vertex_key.json found next to the script — nothing else needed here.')
        else
          reaper.ImGui_TextWrapped(ctx, 'Path to your Google service-account JSON — or just drop a file named vertex_key.json next to this script and leave this blank.')
        end
        reaper.ImGui_PopStyleColor(ctx)

      elseif CONN_MODE == 'gateway' then
        rv, GEMINI_BASE_URL = reaper.ImGui_InputText(ctx, 'Gateway URL',          GEMINI_BASE_URL or '')
        rv, GEMINI_KEY      = reaper.ImGui_InputText(ctx, 'Gateway key (Bearer)', GEMINI_KEY or '', pw_flags)
        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x8899AAFF)
        reaper.ImGui_TextWrapped(ctx, 'OpenAI-compatible API base — the same value you would paste into n8n\'s OpenAI node: the host, or the host plus /v1. The client appends /v1/chat/completions itself, so do not include that path, and do not paste the chat UI address. Example (LiteLLM on a LAN): http://172.18.1.17:14005')
        reaper.ImGui_PopStyleColor(ctx)
      end

      -- Transcription is always ElevenLabs (audio → text); the Gemini matcher
      -- above never touches audio, so this key is always required in direct modes.
      rv, ELEVENLABS_KEY = reaper.ImGui_InputText(ctx, 'ElevenLabs key', ELEVENLABS_KEY or '', pw_flags)
      reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x8899AAFF)
      reaper.ImGui_TextWrapped(ctx, 'Transcription (audio → text) always uses ElevenLabs. Gemini is used only for matching — it never sees the audio.')
      reaper.ImGui_PopStyleColor(ctx)
    end

    rv, _ui_show_keys = reaper.ImGui_Checkbox(ctx, 'Show keys', _ui_show_keys)

    reaper.ImGui_Unindent(ctx, 12)
    reaper.ImGui_Dummy(ctx, 0, 4)
  end

  -- ── Section: Dubbing script (optional) ────────────────
  local script_filled = (SCRIPT_TEXT or '') ~= ''
  local script_open = reaper.ImGui_CollapsingHeader(ctx, '  Dubbing script (optional)')
  _status_dot(script_filled, true)
  if script_open then
    reaper.ImGui_Indent(ctx, 12)
    local rv
    if SK then
      -- A script pasted from a dub may carry voice tags: same two views as
      -- the dub panel. Matching always uses the words only.
      local view = "tags"
      if SK.has_tags(SCRIPT_TEXT) then
        view = SK.view_switch(ctx, "autosync")
        reaper.ImGui_SameLine(ctx)
        reaper.ImGui_TextDisabled(ctx, 'tags are ignored for matching')
      end
      -- 0.15.20: joined letters here too. The dub panel turns them on for
      -- its own boxes, but this window loads its own copy of the editor and
      -- never named a font, so Bangla (and every Indic script) was drawn by
      -- ImGui, which cannot join letters: vowel signs sat on the wrong side
      -- and conjuncts fell apart.
      if SK.joined_font_for then
        SK.joined_font = SK.joined_font_for(
          _LANG_TO_SCRIPT[DUB_LANGUAGE or ""] or "Devanagari")
      end
      if reaper.ImGui_BeginChild(ctx, '##scriptwrap', -1, 140, SK.frame_flags()) then
        -- Indic-capable font for the box itself (used when the joined
        -- picture is unavailable, and for wrap widths).
        local pushed = _ui_font and
          (pcall(reaper.ImGui_PushFont, ctx, _ui_font, 16) or
           pcall(reaper.ImGui_PushFont, ctx, _ui_font))
        local changed, txt = SK.script_box(ctx, '##script', SCRIPT_TEXT or '', view, 5)
        if pushed then pcall(reaper.ImGui_PopFont, ctx) end
        if changed then SCRIPT_TEXT = txt end
        reaper.ImGui_EndChild(ctx)
      end
    else
      rv, SCRIPT_TEXT = reaper.ImGui_InputTextMultiline(
        ctx, '##script', SCRIPT_TEXT or '', -1, 140)
    end
    reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x8899AAFF)
    if SCRIPT_TEXT and SCRIPT_TEXT ~= '' then
      reaper.ImGui_Text(ctx, string.format('%d chars · paragraphs preserved', #SCRIPT_TEXT))
    else
      reaper.ImGui_Text(ctx, 'Paste the dubbing script here — it improves matching.')
    end
    reaper.ImGui_PopStyleColor(ctx)
    reaper.ImGui_Unindent(ctx, 12)
    reaper.ImGui_Dummy(ctx, 0, 4)
  end

  reaper.ImGui_PopStyleColor(ctx, 3)
  reaper.ImGui_Dummy(ctx, 0, 10)
  reaper.ImGui_Separator(ctx)
  reaper.ImGui_Dummy(ctx, 0, 4)

  -- ── Validate before enabling Start (mirrors conn_ok, per mode) ────
  local missing = {}
  if TRACK_VO_NAME  == '' then missing[#missing+1] = 'VO track name'  end
  if TRACK_DUB_NAME == '' then missing[#missing+1] = 'Dub track name' end
  if CONN_MODE == 'server' then
    if (SERVER_URL or '') == '' then missing[#missing+1] = 'Server URL' end
    if (API_TOKEN or '')  == '' then missing[#missing+1] = 'Access token' end
  else
    if CONN_MODE == 'gateway' then
      if (GEMINI_BASE_URL or '') == '' then missing[#missing+1] = 'Gateway URL' end
      if (GEMINI_KEY or '')      == '' then missing[#missing+1] = 'Gateway key (Bearer token)' end
    elseif CONN_MODE == 'vertex' then
      if not has_vertex_file and (VERTEX_KEY_PATH or '') == '' then
        missing[#missing+1] = 'Vertex JSON path (or vertex_key.json next to the script)'
      end
    else -- studio
      if (GEMINI_KEY or '') == '' then missing[#missing+1] = 'Gemini key (AIza…)' end
    end
    if ASR_PROVIDER == 'elevenlabs' and (ELEVENLABS_KEY or '') == '' then
      missing[#missing+1] = 'ElevenLabs key'
    end
  end

  local _disabled = (#missing > 0)
  _ui_begin_disabled(ctx, _disabled)
  local t = os.clock()
  local pulse = 0.5 + 0.5 * math.sin(t * 3.0)
  local r = math.floor(0x22 + pulse * 0x18)
  local g = math.floor(0x88 + pulse * 0x30)
  local b = math.floor(0x33 + pulse * 0x18)
  local idle_col = (r * 0x1000000) + (g * 0x10000) + (b * 0x100) + 0xFF
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Button(),        idle_col)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_ButtonHovered(), 0x44CC55FF)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_ButtonActive(),  0x119911FF)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameRounding(), 12.0)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FramePadding(), 16.0, 10.0)
  if reaper.ImGui_Button(ctx, '▶  Start Sync', 220, 44) then on_start() end
  reaper.ImGui_PopStyleVar(ctx, 2)
  reaper.ImGui_PopStyleColor(ctx, 3)
  _ui_end_disabled(ctx)

  reaper.ImGui_SameLine(ctx)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FrameRounding(), 12.0)
  reaper.ImGui_PushStyleVar(ctx, reaper.ImGui_StyleVar_FramePadding(), 16.0, 10.0)
  if reaper.ImGui_Button(ctx, 'Cancel', 120, 44) then on_cancel() end
  reaper.ImGui_PopStyleVar(ctx, 2)

  if _disabled then
    reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0xFFAA55FF)
    -- v0.10: embedded, the credential half of this list is not editable here —
    -- say where it IS editable instead of listing fields the user cannot find.
    reaper.ImGui_TextWrapped(ctx, 'Missing: ' .. table.concat(missing, ', ')
      .. (EMBED and '   (keys and model: Settings)' or ''))
    reaper.ImGui_PopStyleColor(ctx)
  end

  -- Footer summary chips. Embedded, the dub panel's status bar carries the
  -- summary for the whole window and its About pane owns the updater.
  if not EMBED then
    reaper.ImGui_Dummy(ctx, 0, 8)
    reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x667788FF)
    local sep = '   ·   '
    local backend_label
    if     CONN_MODE == 'server'  then backend_label = 'server: ' .. (SERVER_URL ~= '' and SERVER_URL or '?')
    elseif CONN_MODE == 'studio'  then backend_label = 'AI Studio'
    elseif CONN_MODE == 'vertex'  then backend_label = 'Vertex'
    elseif CONN_MODE == 'gateway' then backend_label = 'gateway: ' .. (GEMINI_BASE_URL ~= '' and GEMINI_BASE_URL or '?')
    else backend_label = '?' end
    local chips = string.format('%s%s%s%s%s%s%s',
      DUB_LANGUAGE or '?', sep, GEMINI_MODEL or '?', sep,
      backend_label, sep, ASR_PROVIDER or '?')
    reaper.ImGui_Text(ctx, chips)
    reaper.ImGui_PopStyleColor(ctx)
    reaper.ImGui_SameLine(ctx)
    if reaper.ImGui_SmallButton(ctx, 'Update...') then run_updater() end
    if reaper.ImGui_IsItemHovered(ctx) then
      reaper.ImGui_SetTooltip(ctx,
        'Get the latest version (runs update.bat / update.sh in a terminal).')
    end
  end

  -- Bundled dubbing app (dubbing/): register its panel as an action on
  -- first click, then run it. Ships with Update... — see dubbing/README.md.
  -- Hidden when EMBED: we are already INSIDE the dub panel's Auto Sync tab,
  -- so opening the dub panel again would be circular.
  if not EMBED then
  reaper.ImGui_SameLine(ctx)
  if reaper.ImGui_SmallButton(ctx, 'Dubbing...') then
    local psep = package.config:sub(1, 1)
    local panel = get_script_dir() .. psep .. "dubbing" .. psep .. "reaper"
                  .. psep .. "Dub_Pipeline_Panel.lua"
    if not file_exists(panel) then
      reaper.MB("Dubbing panel not found at:\n  " .. panel ..
                "\n\nClick Update... first — the dubbing app ships with " ..
                "the latest fast-syncs version.",
                "Dubbing app not installed", 0)
    elseif not reaper.AddRemoveReaScript then
      reaper.MB("This REAPER is too old for automatic action " ..
                "registration.\nLoad it manually: Actions → Show action " ..
                "list → New action → Load ReaScript...\n  " .. panel,
                "Dubbing", 0)
    else
      local dubcmd = reaper.AddRemoveReaScript(true, 0, panel, true)
      if dubcmd and dubcmd ~= 0 then
        reaper.Main_OnCommand(dubcmd, 0)
      else
        reaper.MB("Could not register the dubbing panel script:\n  " ..
                  panel, "Dubbing", 0)
      end
    end
  end
  if reaper.ImGui_IsItemHovered(ctx) then
    reaper.ImGui_SetTooltip(ctx,
      'Open the Dub Pipeline panel — translate, TTS and time-sync a ' ..
      'voice recording (bundled dubbing/ app).')
  end
  end

  reaper.ImGui_PopStyleVar(ctx, 4)
end

-- ─── Running phase (progress bar + Progress/Logs tabs) ────
local function ui_phase_running(ctx, elapsed_s)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x55AAFFFF)
  reaper.ImGui_Text(ctx, _spinner_glyph() .. '  Running...')
  reaper.ImGui_PopStyleColor(ctx)
  reaper.ImGui_SameLine(ctx)

  local time_str = string.format('  %02d:%02d elapsed',
    math.floor(elapsed_s / 60), elapsed_s % 60)
  if _ui_progress > 0.05 and _ui_progress < 0.99 then
    local eta_s = math.floor(elapsed_s * (1.0 - _ui_progress) / _ui_progress)
    time_str = time_str .. string.format('  ·  ETA ~%02d:%02d',
      math.floor(eta_s / 60), eta_s % 60)
  end
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0xAAAAAAFF)
  reaper.ImGui_Text(ctx, time_str)
  reaper.ImGui_PopStyleColor(ctx)

  reaper.ImGui_SameLine(ctx)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Button(),        0x883333FF)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_ButtonHovered(), 0xAA4444FF)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_ButtonActive(),  0x661111FF)
  if reaper.ImGui_Button(ctx, 'Cancel', 80, 0) then cancel_python() end
  reaper.ImGui_PopStyleColor(ctx, 3)

  reaper.ImGui_Dummy(ctx, 0, 4)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_PlotHistogram(), 0x3388FFFF)
  reaper.ImGui_ProgressBar(ctx, _ui_progress, -1, 22,
    string.format('%.0f%%', _ui_progress * 100))
  reaper.ImGui_PopStyleColor(ctx)
  reaper.ImGui_Dummy(ctx, 0, 4)

  if reaper.ImGui_BeginTabBar(ctx, '##runtabs') then
    if reaper.ImGui_BeginTabItem(ctx, 'Progress') then
      reaper.ImGui_Dummy(ctx, 0, 6)
      local steps = {
        'Step 1/3 -- Writing config',
        'Step 2/3 -- AI matching (Python)',
        'Step 3/3 -- Applying to timeline',
      }
      for i, label in ipairs(steps) do
        local done   = (_ui_step_idx > i)
        local active = (_ui_step_idx == i)
        local color  = done and 0x55DD55FF or (active and 0xFFCC55FF or 0x666666FF)
        local mark   = done and '[done]' or (active and '[-->]' or '[ ]')
        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), color)
        reaper.ImGui_Text(ctx, mark .. '  ' .. label)
        reaper.ImGui_PopStyleColor(ctx)
      end
      if _ui_step_idx == 2 then
        reaper.ImGui_Dummy(ctx, 0, 8)
        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0xAAAAAAFF)
        if _poll_step_phase == 1 and _ui_en_total > 0 then
          reaper.ImGui_Text(ctx, string.format('    Transcribing EN clips : %d / %d', _ui_en_done, _ui_en_total))
        elseif _poll_step_phase == 2 and _ui_dub_total > 0 then
          reaper.ImGui_Text(ctx, string.format('    Transcribing DUB clips: %d / %d', _ui_dub_done, _ui_dub_total))
        elseif _poll_step_phase == 3 then
          reaper.ImGui_Text(ctx, '    Waiting for AI matcher response...')
        elseif _poll_step_phase == 4 then
          reaper.ImGui_Text(ctx, '    Placing clips on timeline...')
        end
        reaper.ImGui_PopStyleColor(ctx)
      end
      reaper.ImGui_EndTabItem(ctx)
    end

    if reaper.ImGui_BeginTabItem(ctx, 'Logs') then
      if reaper.ImGui_BeginChild(ctx, '##loglines', -1, -30, _child_border_flag()) then
        if _ui_font then pcall(reaper.ImGui_PushFont, ctx, _ui_font, 16) end
        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0xBBBBBBFF)
        local start = math.max(1, #_log_buffer - 200)
        for i = start, #_log_buffer do
          reaper.ImGui_Text(ctx, _log_buffer[i])
        end
        reaper.ImGui_PopStyleColor(ctx)
        if _ui_font then pcall(reaper.ImGui_PopFont, ctx) end
        if _log_autoscroll then reaper.ImGui_SetScrollHereY(ctx, 1.0) end
        reaper.ImGui_EndChild(ctx)
      end
      local rv
      rv, _log_autoscroll = reaper.ImGui_Checkbox(ctx, 'Auto-scroll', _log_autoscroll)
      reaper.ImGui_SameLine(ctx)
      if reaper.ImGui_Button(ctx, 'Open log in editor') then
        if _poll_log_path then open_path(_poll_log_path) end
      end
      reaper.ImGui_EndTabItem(ctx)
    end
    reaper.ImGui_EndTabBar(ctx)
  end
end

-- ─── Success phase ────────────────────────────────────────
local function ui_phase_success(ctx, on_close)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0x55DD55FF)
  reaper.ImGui_Text(ctx, 'Successful')
  reaper.ImGui_PopStyleColor(ctx)
  reaper.ImGui_Separator(ctx)
  reaper.ImGui_Dummy(ctx, 0, 8)

  if _ui_result then
    reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0xDDDDDDFF)
    reaper.ImGui_Text(ctx, _ui_result)
    reaper.ImGui_PopStyleColor(ctx)
  end
  if EX and _ui_notes then EX.render_notes(ctx, _ui_notes) end

  if #_ui_results_rows > 0 then
    reaper.ImGui_Dummy(ctx, 0, 8)
    local hdr = string.format('Per-clip results (%d)', #_ui_results_rows)
    if reaper.ImGui_CollapsingHeader(ctx, hdr) then
      local tflags = 0
      if reaper.ImGui_TableFlags_Borders   then tflags = tflags | reaper.ImGui_TableFlags_Borders() end
      if reaper.ImGui_TableFlags_RowBg     then tflags = tflags | reaper.ImGui_TableFlags_RowBg()    end
      if reaper.ImGui_TableFlags_ScrollY   then tflags = tflags | reaper.ImGui_TableFlags_ScrollY()  end
      if reaper.ImGui_TableFlags_Resizable then tflags = tflags | reaper.ImGui_TableFlags_Resizable() end
      if reaper.ImGui_BeginTable(ctx, '##results', 3, tflags, 0, 240) then
        reaper.ImGui_TableSetupColumn(ctx, 'Dub #')
        reaper.ImGui_TableSetupColumn(ctx, 'Status')
        reaper.ImGui_TableSetupColumn(ctx, 'New pos (s)')
        reaper.ImGui_TableHeadersRow(ctx)
        for _, r in ipairs(_ui_results_rows) do
          reaper.ImGui_TableNextRow(ctx)
          reaper.ImGui_TableSetColumnIndex(ctx, 0)
          reaper.ImGui_Text(ctx, tostring(r.dub_id or '?'))
          reaper.ImGui_TableSetColumnIndex(ctx, 1)
          local color = 0xAAAAAAFF
          if r.status == 'matched'      then color = 0x55DD55FF
          elseif r.status == 'unmatched' then color = 0xFFAA55FF
          elseif r.status == 'missing_file' then color = 0xFF5555FF end
          reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), color)
          reaper.ImGui_Text(ctx, r.status or '-')
          reaper.ImGui_PopStyleColor(ctx)
          reaper.ImGui_TableSetColumnIndex(ctx, 2)
          reaper.ImGui_Text(ctx, r.new_position and string.format('%.3f', r.new_position) or '-')
        end
        reaper.ImGui_EndTable(ctx)
      end
    end
  end

  if _fb_card then _fb_card:render(ctx) end

  reaper.ImGui_Dummy(ctx, 0, 12)
  reaper.ImGui_Separator(ctx)
  if reaper.ImGui_Button(ctx, 'Close', 120, 32) then on_close() end
  reaper.ImGui_SameLine(ctx)
  if reaper.ImGui_Button(ctx, 'Run again', 120, 32) then
    _ui_phase = 'setup'; _log_buffer = {}; _ui_result = nil; _ui_notes = nil
    _ui_step_idx = 0; _ui_progress = 0.0
    _ui_en_total = 0; _ui_dub_total = 0; _ui_en_done = 0; _ui_dub_done = 0
    _poll_step_phase = 0; _ui_cancelled = false; _ui_results_rows = {}
  end
end

-- ─── Failure phase ────────────────────────────────────────
local function ui_phase_failure(ctx, on_close)
  reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0xFF5555FF)
  reaper.ImGui_Text(ctx, 'Failed')
  reaper.ImGui_PopStyleColor(ctx)
  reaper.ImGui_Separator(ctx)
  reaper.ImGui_Dummy(ctx, 0, 8)

  if _ui_failure then
    -- 0.15.13: the reason in plain words first; the raw log is folded away
    -- underneath for whoever needs it. No reason (module missing) → the
    -- log shows open, exactly as before.
    local reason = EX and _ui_failure.reason
    if reason then
      EX.render(ctx, reason)
      reaper.ImGui_Dummy(ctx, 0, 8)
    end
    if not reason or reaper.ImGui_CollapsingHeader(ctx, 'Technical details (log)') then
      if reaper.ImGui_BeginChild(ctx, '##errtail', -1, 240, _child_border_flag()) then
        reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0xFFAAAAFF)
        reaper.ImGui_Text(ctx, _ui_failure.error_tail or '(no output)')
        reaper.ImGui_PopStyleColor(ctx)
        reaper.ImGui_EndChild(ctx)
      end
      reaper.ImGui_Dummy(ctx, 0, 6)
      reaper.ImGui_PushStyleColor(ctx, reaper.ImGui_Col_Text(), 0xAAAAAAFF)
      reaper.ImGui_Text(ctx, 'Full log: ' .. (_ui_failure.log_path or ''))
      reaper.ImGui_PopStyleColor(ctx)
    end
  end

  if _fb_card then _fb_card:render(ctx) end

  reaper.ImGui_Dummy(ctx, 0, 12)
  reaper.ImGui_Separator(ctx)
  if reaper.ImGui_Button(ctx, 'Close', 120, 32) then on_close() end
  reaper.ImGui_SameLine(ctx)
  if reaper.ImGui_Button(ctx, 'Back to setup', 140, 32) then
    _ui_phase = 'setup'; _ui_failure = nil; _ui_progress = 0.0
    _ui_en_total = 0; _ui_dub_total = 0; _ui_en_done = 0; _ui_dub_done = 0
    _poll_step_phase = 0; _ui_cancelled = false; _ui_results_rows = {}
  end
end


-- ═══════════════════════════════════════════════════════════
-- LIVE LOG TAIL + RESULT HANDLING
-- ═══════════════════════════════════════════════════════════

-- Copy this run's log next to its REAPER project and arm the star card.
-- `status` is "ok" | "failed" | "cancelled"; `extra` is what the panel showed.
local function finish_run_feedback(status, extra)
  if not FB then return end
  if not _fb_version then
    local v = read_file(get_script_dir() .. package.config:sub(1, 1)
                        .. "VERSION") or ""
    _fb_version = (v:match("^%s*([^\r\n]*)") or ""):match("^(.-)%s*$") or ""
  end
  local saved = FB.archive_log({
    app_root = get_script_dir(), pipeline = "AutoSync", status = status,
    log_path = _poll_log_path, started = _poll_start_time,
    version = _fb_version, project = _fb_project, extra = extra,
  })
  if saved then log("  Log saved: " .. saved) end
  if status == "cancelled" then
    if _fb_card then _fb_card:reset() end
    return
  end
  if not _fb_card then
    _fb_card = FB.new_card({
      app_root = get_script_dir(),
      get_python = function()
        if PYTHON_CMD ~= "" then return PYTHON_CMD end
        return find_python()
      end,
    })
  end
  local _, pfn = reaper.EnumProjects(-1, "")
  _fb_card:start({
    pipeline = "Auto Sync", status = status, log = saved,
    started = _poll_start_time, finished = os.time(),
    version = _fb_version,
    project_name = (pfn or ""):match("([^/\\]+)$") or "",
  })
end

local function on_python_done(success)
  if not success then return end

  _ui_step_idx     = 3
  _poll_step_phase = 4
  _ui_progress     = 0.92
  _ui_step_label   = "Applying to timeline..."
  log("\n[STEP 3] Applying results to timeline...")

  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)

  local moved, unmatched = apply_results(_poll_results_path, _poll_dub_items)

  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("Auto Sync Pipeline", -1)

  _ui_progress = 1.0

  -- Summary shown on the success phase of the GUI.
  local s = read_summary(_poll_results_path)
  local elapsed = os.time() - _poll_start_time
  local msg
  if s then
    msg = string.format(
      "Done in %ds!\n\n"                          ..
      "VO items analysed  : %s\n"                 ..
      "Dub items matched  : %s / %s\n"            ..
      "Dub items unmatched: %s\n\n"               ..
      'Unmatched → "%s" track\n\n'                ..
      "Model   : %s\n"                            ..
      "Language: %s\n"                            ..
      "Backend : %s\n\n"                          ..
      "Tip: use scripts_optional/Sync_Item.lua\n" ..
      "to manually fix\n"                         ..
      "any remaining unmatched items.",
      elapsed, s.total_en, s.matched, s.total_dub,
      s.unmatched, TRACK_UNSYNC,
      s.model, s.language, s.backend)

    -- Problems the worker found go ABOVE the tip, where they are read.
    if s.problems and #s.problems > 0 then
      local probs = { "", "── Problems found ──" }
      for _, pr in ipairs(s.problems) do
        probs[#probs + 1] = string.format("[%s] %s", pr.severity, pr.message)
      end
      msg = msg .. "\n" .. table.concat(probs, "\n")
    end
  else
    msg = string.format(
      "Done in %ds!\n\nMoved: %d\nUnmatched: %d\n\n" ..
      'Unmatched items are on "%s" track.',
      elapsed, moved, unmatched, TRACK_UNSYNC)
  end
  local over = count_overlaps(_poll_dub_items)
  if over > 0 then
    local note = string.format("%d synced clip(s) sit on top of Dub clips " ..
      "that were not part of this sync. Check those spots.", over)
    log("  [WARN] " .. note)
    msg = msg .. "\n\n" .. note
  end

  _ui_result = msg
  _ui_phase  = "success"
end

-- Poll the log/done files. Driven by the ImGui frame loop (NOT reaper.defer)
-- so log appends + spinner stay in sync with rendering. Updates UI state and
-- flips _ui_phase to success/failure when the run ends.
local function poll_python_step()
  -- Read new log content → console + UI buffer, and advance progress.
  local f = io.open(_poll_log_path, "r")
  if f then
    local content = f:read("*a")
    f:close()
    if content and #content > _poll_last_size then
      local new_text = content:sub(_poll_last_size + 1)
      for line in new_text:gmatch("([^\n]*)\n?") do
        if line and line ~= "" then
          if not EMBED then reaper.ShowConsoleMsg("  " .. line .. "\n") end
          log_append("  " .. line)
          if line:find("STEP 1", 1, true) then
            _ui_step_idx = math.max(_ui_step_idx, 1); _poll_step_phase = 1
            _ui_progress = math.max(_ui_progress, 0.08)
          end
          if line:find("STEP 2", 1, true) then
            _ui_step_idx = math.max(_ui_step_idx, 2); _poll_step_phase = 2
            _ui_progress = math.max(_ui_progress, 0.40)
          end
          if line:find("STEP 3", 1, true) then
            _poll_step_phase = 3; _ui_progress = math.max(_ui_progress, 0.75)
          end
          -- Long videos are matched in parts: "PART 400/950" moves the bar
          -- through 75–88% instead of letting it look stuck.
          local pd, pt = line:match("PART (%d+)/(%d+)")
          if pd and tonumber(pt) > 0 then
            _ui_progress = math.max(_ui_progress,
              0.75 + 0.13 * math.min(1, tonumber(pd) / tonumber(pt)))
          end
          if line:find("STEP 4", 1, true) then
            _poll_step_phase = 4; _ui_progress = math.max(_ui_progress, 0.88)
          end
          if line:match("%[%s*%d+%]%s+\"") then
            if _poll_step_phase == 1 then
              _ui_en_done = _ui_en_done + 1
              if _ui_en_total > 0 then
                _ui_progress = math.max(_ui_progress,
                  0.08 + (_ui_en_done / _ui_en_total) * 0.32)
              end
            elseif _poll_step_phase == 2 then
              _ui_dub_done = _ui_dub_done + 1
              if _ui_dub_total > 0 then
                _ui_progress = math.max(_ui_progress,
                  0.40 + (_ui_dub_done / _ui_dub_total) * 0.35)
              end
            end
          end
        end
      end
      _poll_last_size = #content
    end
  end

  -- Done? (done file present with exit code)
  local df = io.open(_poll_done_path, "r")
  if df then
    local exit_code_str = df:read("*a")
    df:close()
    if exit_code_str and exit_code_str:match("%d") then
      local exit_code = tonumber(exit_code_str:match("(%d+)"))
      local f2 = io.open(_poll_log_path, "r")
      if f2 then
        local final = f2:read("*a")
        f2:close()
        if final and #final > _poll_last_size then
          for line in final:sub(_poll_last_size + 1):gmatch("([^\n]*)\n?") do
            if line and line ~= "" then
              if not EMBED then reaper.ShowConsoleMsg("  " .. line .. "\n") end
              log_append("  " .. line)
            end
          end
        end
      end

      local elapsed = os.time() - _poll_start_time
      log(string.format("\n──── Python finished in %ds (exit code %d) ────",
        elapsed, exit_code or -1))
      os.remove(_poll_done_path)

      if (exit_code == 0) and file_exists(_poll_results_path) then
        on_python_done(true)
        -- Finished — but a known warning (English one long clip, some
        -- unmatched…) explains a bad-looking result, so say it on screen.
        _ui_notes = EX and EX.notes(read_file(_poll_log_path) or "") or nil
        finish_run_feedback("ok", _ui_result)
      else
        local python_log = read_file(_poll_log_path) or "(no output)"
        local short_log = python_log
        if #short_log > 1200 then short_log = "...\n" .. short_log:sub(-1200) end
        local status = _ui_cancelled and "cancelled" or "failed"
        if _ui_cancelled then
          _ui_failure = { error_tail = "Cancelled by user.\n\n" .. short_log,
                          log_path = _poll_log_path }
        else
          _ui_failure = { error_tail = short_log, log_path = _poll_log_path }
        end
        -- The WHOLE log is read for the reason, not just the tail: the
        -- cause is often far above the last lines.
        if EX then _ui_failure.reason = EX.diagnose(python_log, status) end
        _ui_phase = "failure"
        -- The reason goes into the saved log too, so a report carries it.
        local extra = _ui_failure.error_tail
        if EX then
          local why = EX.as_text(_ui_failure.reason)
          if why ~= "" then extra = why .. "\n\n" .. extra end
        end
        finish_run_feedback(status, extra)
      end
      return
    end
  end

  -- Watchdog: run_sync.py writes its "[run_sync] launching:" line within a
  -- couple of seconds of a successful start. If the log is still empty after
  -- 90 s, the launch failed in a way we couldn't detect — surface it instead
  -- of spinning the spinner forever.
  if _poll_last_size == 0 and (os.time() - _poll_start_time) > 90 then
    log("\nERROR: no output from Python after 90 s — launch likely failed.")
    _ui_failure = {
      error_tail = "Python produced no output for 90 seconds — the launch " ..
                   "probably failed.\n\nThings to check:\n" ..
                   "  - the venv exists and runs — run the updater " ..
                   "(update.bat / update.sh) once;\n" ..
                   "    it rebuilds a broken venv automatically\n" ..
                   "  - the interpreter path is valid",
      log_path = _poll_log_path,
    }
    if EX then _ui_failure.reason = EX.diagnose(_ui_failure.error_tail, "failed") end
    _ui_phase = "failure"
    finish_run_feedback("failed", _ui_failure.error_tail)
    return
  end
end


-- ═══════════════════════════════════════════════════════════
-- ORCHESTRATION — validate inputs and launch the Python matcher
-- ═══════════════════════════════════════════════════════════
-- Called when the user clicks "Start Sync". Returns true if Python was
-- launched and the UI should switch to the running phase; false (with a
-- banner set) to stay on the setup form.
local function start_sync_run()
  ui_clear_banner()
  _apply_conn_mode()   -- ensure API_BASE / GEMINI_BACKEND match the chosen mode
  save_settings()
  -- Embedded: don't wipe the shared REAPER console (the dub panel and the
  -- user may be relying on it). The run's own log lives in _log_buffer.
  if not EMBED then reaper.ClearConsole() end
  _log_buffer = {}

  -- ── Auto-detect Python ────────────────────────────────
  local py = find_python()
  if not py then
    if not ensure_setup() then return false end
    py = find_python()
    if not py then
      ui_set_banner("error",
        "Could not find a Python interpreter even after setup. " ..
        (_is_windows()
          and "Install Python 3.11+ (python.org) and re-run setup.bat."
          or  "Install Python 3.11+ and re-run setup.sh."))
      return false
    end
  end
  if _venv_broken then
    -- The venv exists but its Python no longer runs (removed/upgraded).
    -- Running on a system interpreter instead would break direct-mode
    -- installs and mask the problem — offer the rebuild now; the user
    -- clicks Start again once setup finishes.
    ensure_setup()
    return false
  end
  PYTHON_CMD = py
  log(string.format("  Python    : %s", PYTHON_CMD))

  -- ── Find tracks ───────────────────────────────────────
  local track_vo  = find_track_by_name(TRACK_VO_NAME)
  local track_dub = find_track_by_name(TRACK_DUB_NAME)
  if not track_vo then
    ui_set_banner("error", 'Track "' .. TRACK_VO_NAME ..
      '" not found. Check the name matches exactly (capital letters matter).')
    return false
  end
  if not track_dub then
    ui_set_banner("error", 'Track "' .. TRACK_DUB_NAME ..
      '" not found. Check the name matches exactly (capital letters matter).')
    return false
  end

  local vo_items  = get_items_sorted(track_vo)
  local dub_items = get_items_sorted(track_dub)
  if #vo_items == 0 then
    ui_set_banner("error", 'No items on track "' .. TRACK_VO_NAME ..
      '". Import English audio and use Dynamic Split first.')
    return false
  end
  if #dub_items == 0 then
    ui_set_banner("error", 'No items on track "' .. TRACK_DUB_NAME ..
      '". Import dubbed audio and use Dynamic Split first.')
    return false
  end

  -- Partial sync: keep only the selected Dub clips / marked English.
  local en_scope, dub_scope, area = scope_items(vo_items, dub_items)
  if not en_scope then
    ui_set_banner("error", dub_scope)
    return false
  end
  vo_items, dub_items = en_scope, dub_scope

  log("\n" .. string.rep("=", 60))
  log("  AUTO SYNC PIPELINE v1.1")
  log(string.rep("=", 60))
  log(string.format("  VO items  : %d", #vo_items))
  log(string.format("  Dub items : %d", #dub_items))
  if SYNC_SCOPE == "selected" then
    log("  Scope     : selected Dub clips only" .. (area and
      string.format(", English %.1fs – %.1fs", area[1], area[2]) or ""))
  end
  log(string.format("  Language  : %s", DUB_LANGUAGE))
  log(string.format("  ASR       : %s", ASR_PROVIDER))
  log(string.format("  Matcher   : Gemini (%s, model: %s)", GEMINI_BACKEND, GEMINI_MODEL))
  if API_BASE ~= "" then
    log(string.format("  Backend   : server proxy (%s)", API_BASE))
  elseif GEMINI_BACKEND == "gateway" then
    log(string.format("  Backend   : gateway (%s)",
        (GEMINI_BASE_URL ~= "" and GEMINI_BASE_URL or "NO URL SET!")))
  else
    log("  Backend   : direct (keys on this machine)")
  end
  if SCRIPT_TEXT and SCRIPT_TEXT ~= "" then
    log(string.format("  Script    : loaded (%d chars)", #SCRIPT_TEXT))
  end

  local script_dir   = get_script_dir()
  local results_path = script_dir .. "/sync_results.json"
  os.remove(results_path)

  _ui_step_idx = 1
  log("\n[STEP 1] Writing config JSON...")
  local config_path = write_config(vo_items, dub_items, results_path)
  if not config_path then
    ui_set_banner("error", "Could not write sync_config.json next to the script.")
    return false
  end
  log("  Written: " .. config_path)

  local cmd, log_path, done_path = build_python_cmd(config_path)
  if not cmd then
    ui_set_banner("error", "sync_matcher.py or run_sync.py is missing next to this script.")
    return false
  end
  os.remove(done_path)

  -- Truncate the stale log so the poller reads only this run's output.
  local lf = io.open(log_path, "w")
  if lf then lf:close() end
  -- Clear any stale PID so a Cancel can't signal a recycled, unrelated PID.
  os.remove(script_dir .. "/sync_python_pid.txt")

  local asr_info = "ASR: elevenlabs"
  do
    -- Transcription is always ElevenLabs; matching is always Gemini.
    if MATCH_MODE == "gemini" then
      asr_info = asr_info .. " (ElevenLabs + Gemini semantic match)"
    elseif GEMINI_KEY and GEMINI_KEY ~= "" then
      asr_info = asr_info .. " (ElevenLabs + Gemini translate)"
    else
      asr_info = asr_info .. " (ElevenLabs Scribe)"
    end
  end

  _ui_step_idx = 2
  log("\n[STEP 2] Launching AI matcher in background...")
  log("  Mode     : " .. MATCH_MODE)
  log("  " .. asr_info)
  log("  Language : " .. DUB_LANGUAGE)
  log("  Log file : " .. log_path)
  log("\n──── Live Python output ────────────────────────────────")

  _poll_log_path     = log_path
  _poll_done_path    = done_path
  _poll_results_path = results_path
  _poll_dub_items    = dub_items
  _poll_last_size    = 0
  _poll_start_time   = os.time()
  _fb_project        = reaper.EnumProjects(-1, "")
  if _fb_card then _fb_card:reset() end

  -- Progress tracking for the running phase.
  _ui_progress     = 0.05
  _ui_en_total     = #vo_items
  _ui_dub_total    = #dub_items
  _ui_en_done      = 0
  _ui_dub_done     = 0
  _poll_step_phase = 0
  _ui_cancelled    = false
  _ui_results_rows = {}

  -- Launch (non-blocking).
  --  Windows: ExecProcess(-2) = fire-and-forget CreateProcess (no console
  --  window). Falls back to start /b on very old REAPER builds.
  --  macOS: shell launch with trailing & (needed for the redirect syntax).
  if _is_windows() then
    if reaper.ExecProcess then
      local ret = reaper.ExecProcess(cmd, -2)
      if ret == nil then
        ui_set_banner("error",
          "Could not launch Python. Check the interpreter path " ..
          "(re-run setup.bat if the venv was deleted).")
        return false
      end
    else
      os.execute('start "" /b ' .. cmd)
    end
  else
    os.execute(cmd)
  end

  _ui_phase = "running"
  return true
end


-- ═══════════════════════════════════════════════════════════
-- MAIN — single ReaImGui frame loop drives all phases
-- ═══════════════════════════════════════════════════════════

-- Render whichever phase is active into `ctx`. Shared by the standalone
-- window (main's frame) and the embedded "Auto Sync" tab in the dub panel.
-- `on_close` fires from the setup Cancel and the success/failure Close
-- buttons (standalone → closes the window; embedded → closes the dub panel).
-- The running phase owns its own Cancel button (→ cancel_python), so it
-- takes no on_close.
local function render_active_phase(ctx, on_close)
  on_close = on_close or function() end
  if _ui_phase == "setup" then
    ui_phase_setup(ctx, start_sync_run, on_close)
  elseif _ui_phase == "running" then
    local elapsed = os.time() - _poll_start_time
    ui_phase_running(ctx, elapsed)
  elseif _ui_phase == "success" then
    ui_phase_success(ctx, on_close)
  elseif _ui_phase == "failure" then
    ui_phase_failure(ctx, on_close)
  end
end

local function main()
  -- ReaImGui is required. Show a one-time install prompt and exit if missing.
  if not imgui_available() then
    -- If ReaPack is installed, offer to add the repo + open the browser for the
    -- user automatically (removes most of the manual steps).
    if reaper.APIExists and reaper.APIExists('ReaPack_AddSetRepository') then
      -- Yes / No / Cancel  (type 3): Yes = auto, No = manual steps, Cancel = quit.
      local choice = reaper.ShowMessageBox(
        "This script needs ReaImGui (free).\n\n" ..
        "ReaPack was detected. Install ReaImGui automatically?\n" ..
        "(This adds the repository and opens the package browser so you\n" ..
        "just click Install → Apply, then restart REAPER.)\n\n" ..
        "Yes  = do it automatically\n" ..
        "No   = show me the manual steps instead\n" ..
        "Cancel = quit",
        "ReaImGui not installed", 3)
      if choice == 6 then       -- Yes
        if try_reapack_install() then return end
        -- install flow failed (e.g. repo add rejected) → fall through to the
        -- manual instructions below instead of exiting silently.
      elseif choice == 2 then   -- Cancel
        return
      end
      -- choice == 7 (No): fall through to the manual instructions below.
    else
      -- No ReaPack either — offer to download the ReaPack extension itself
      -- into UserPlugins, so after one restart the automatic ReaImGui flow
      -- above can run.
      local choice = reaper.ShowMessageBox(
        "This script needs ReaImGui, which installs through ReaPack —\n" ..
        "and ReaPack is not installed yet either.\n\n" ..
        "Install ReaPack automatically now?\n" ..
        "(Downloads the official extension into REAPER's UserPlugins\n" ..
        "folder. Then: restart REAPER, run this script again, and it\n" ..
        "will offer to install ReaImGui for you.)\n\n" ..
        "Yes  = do it automatically\n" ..
        "No   = show me the manual steps instead\n" ..
        "Cancel = quit",
        "ReaImGui + ReaPack not installed", 3)
      if choice == 6 then       -- Yes
        if try_reapack_bootstrap() then
          reaper.ShowMessageBox(
            "ReaPack was installed.\n\n" ..
            "  1. Restart REAPER.\n" ..
            "  2. Run this script again — it will offer to install\n" ..
            "     ReaImGui automatically.",
            "Restart REAPER", 0)
        else
          reaper.ShowMessageBox(
            "Automatic download failed (offline, or an unusual REAPER\n" ..
            "build). Install ReaPack manually from https://reapack.com\n" ..
            "— opening that page now — then run this script again.",
            "Download failed", 0)
          open_url("https://reapack.com/user-guide#installation")
        end
        return
      elseif choice == 2 then   -- Cancel
        return
      end
      -- No: fall through to the manual instructions below.
    end

    -- Manual fallback, tailored to whether ReaPack is present: its menu steps
    -- only make sense if the user actually has ReaPack.
    local has_reapack = reaper.APIExists and reaper.APIExists('ReaPack_AddSetRepository')
    if has_reapack then
      local choice = reaper.ShowMessageBox(
        "This script needs ReaImGui (free).\n\n" ..
        "Quickest install (REAPER must restart after):\n" ..
        "  1. Extensions - ReaPack - Import repositories...\n" ..
        "  2. Paste:\n" ..
        "     " .. REAIMGUI_REPO_URL .. "\n" ..
        "  3. Extensions - ReaPack - Browse packages - search\n" ..
        "     'ReaImGui' - right-click - Install - Apply.\n" ..
        "  4. Restart REAPER and run this script again.\n\n" ..
        "Open the ReaImGui homepage in your browser now?",
        "ReaImGui not installed", 4)
      if choice == 6 then
        open_url("https://github.com/cfillion/reaimgui#installation")
      end
    else
      local choice = reaper.ShowMessageBox(
        "This script needs ReaImGui, which installs through ReaPack —\n" ..
        "and neither is installed yet.\n\n" ..
        "Manual setup (REAPER must restart along the way):\n" ..
        "  1. Install ReaPack from https://reapack.com, then restart\n" ..
        "     REAPER.\n" ..
        "  2. Run this script again — it will offer to install ReaImGui\n" ..
        "     for you (or use ReaPack's Browse packages to add it).\n\n" ..
        "Open the ReaPack website now?",
        "ReaPack not installed", 4)
      if choice == 6 then
        open_url("https://reapack.com/")
      end
    end
    return
  end

  reaper.ClearConsole()
  _ui_ctx  = reaper.ImGui_CreateContext('Auto Sync Pipeline')
  -- 0.15.20: one font per script, made once each, swapped when the
  -- language changes (see _attach_unicode_font).
  local _fonts_by_script, _font_script = {}, nil
  local function font_tick()
    local script = _LANG_TO_SCRIPT[DUB_LANGUAGE or ""] or "Devanagari"
    if script == _font_script then return end
    _font_script = script
    if _fonts_by_script[script] == nil then
      _fonts_by_script[script] = _attach_unicode_font(_ui_ctx, script) or false
    end
    _ui_font = _fonts_by_script[script] or nil
  end
  font_tick()

  local function close_window() _ui_window_open = false end

  -- v0.7: app version from the root VERSION file (read once per launch).
  local _app_version = ""
  do
    local f = io.open(get_script_dir() .. package.config:sub(1, 1) .. "VERSION", "r")
    if f then
      _app_version = (f:read("*l") or ""):match("^%s*(.-)%s*$") or ""
      f:close()
    end
  end

  -- ReaImGui restores this window's last position from its own .ini. A stale
  -- position (monitor unplugged, or a corrupted negative cache) leaves the
  -- window fully off-screen: the action runs, nothing appears. Same rescue as
  -- the Dub Pipeline panel: once per session, move it back only when the
  -- title bar is unreachable on the nearest monitor's work area.
  local _pos_checked = false
  local _pos_fix     = nil   -- {x, y} to apply before the NEXT Begin()

  local function check_offscreen(ctx)
    if _pos_checked then return end
    _pos_checked = true
    if not (reaper.ImGui_GetWindowPos and reaper.ImGui_SetNextWindowPos
            and reaper.my_getViewport) then return end
    local ok, x, y = pcall(reaper.ImGui_GetWindowPos, ctx)
    if not ok or type(x) ~= "number" or type(y) ~= "number" then return end
    local w, h = 680, 720
    if reaper.ImGui_GetWindowSize then
      local ok2, gw, gh = pcall(reaper.ImGui_GetWindowSize, ctx)
      if ok2 and type(gw) == "number" and gw > 0 then w, h = gw, gh end
    end
    local okv, l, t, r, b = pcall(reaper.my_getViewport,
                                  x, y, x + w, y + h,
                                  x, y, x + w, y + h, true)
    if not okv or type(l) ~= "number" then return end
    if x >= l - 8 and y >= t - 8 and x <= r - 80 and y <= b - 40 then return end
    _pos_fix = { l + 60, t + 60 }
    log_append(string.format(
      "[ui] Window was off-screen at %d,%d (monitor work area %d,%d..%d,%d)"
      .. " - moved it back on screen.", x, y, l, t, r, b))
  end

  local function frame()
    font_tick()
    if _pos_fix then
      reaper.ImGui_SetNextWindowPos(_ui_ctx, _pos_fix[1], _pos_fix[2])
      _pos_fix = nil
    end
    reaper.ImGui_SetNextWindowSize(_ui_ctx, 680, 720, reaper.ImGui_Cond_FirstUseEver())
    -- v0.7: version in the title bar. "###" pins the window ID so later
    -- bumps don't reset the saved window position (only this rename does,
    -- once).
    local visible, open = reaper.ImGui_Begin(_ui_ctx,
      'Auto Sync Pipeline' .. (_app_version ~= '' and ('  v' .. _app_version) or '')
      .. '###auto_sync_pipeline',
      true, reaper.ImGui_WindowFlags_NoCollapse())
    -- Outside the `visible` guard: a fully off-screen window can report
    -- itself as not visible — the exact case that needs the rescue.
    check_offscreen(_ui_ctx)
    if visible then
      if _ui_phase == "running" then
        poll_python_step()   -- refresh log/progress before rendering
      end
      render_active_phase(_ui_ctx, close_window)
      -- ReaImGui calls End() ONLY when Begin() returned true (see the note in
      -- Dub_Pipeline_Panel.lua V5.ui_settings_window). NoCollapse makes the
      -- not-visible branch rare here, but a fully clipped window still hits
      -- it — which is exactly what check_offscreen() above is for.
      reaper.ImGui_End(_ui_ctx)
    end
    _ui_window_open = _ui_window_open and open
    if _ui_window_open then
      reaper.defer(frame)
    end
    -- If the window closes mid-run the Python keeps running in the background
    -- (it still writes the log + done files); we simply stop polling.
  end

  reaper.defer(frame)
end

if EMBED then
  -- Module for the dubbing panel's "Auto Sync" tab. It shares the dub
  -- panel's ImGui context (passed to render each frame); it never creates a
  -- window, context, font, or defer loop of its own. Settings were already
  -- loaded above (load_settings at file load). poll() must run every frame
  -- so a sync run keeps progressing even when another tab is showing.
  return {
    render = function(ctx, on_close) render_active_phase(ctx, on_close) end,
    poll   = function() if _ui_phase == "running" then poll_python_step() end end,
    is_running = function() return _ui_phase == "running" end,
    reload_settings = function() load_settings() end,
  }
else
  -- v1.2: the bundled Dub Pipeline panel is the app now — Auto Sync lives
  -- inside it as a tab. When the panel is present (any install updated via
  -- Update...), REDIRECT there: register it as an action and run it, so
  -- every old toolbar button / action pointing at THIS script opens the new
  -- one-window app instead of the legacy standalone window. Users keep
  -- pressing the same button they always did; only the window changes.
  -- Falls back to the classic window when the panel is missing (partial
  -- install) or REAPER is too old to register scripts.
  local function launch_dub_panel()
    local psep  = package.config:sub(1, 1)
    local panel = get_script_dir() .. psep .. "dubbing" .. psep .. "reaper"
                  .. psep .. "Dub_Pipeline_Panel.lua"
    if not file_exists(panel) then return false end
    if not reaper.AddRemoveReaScript then return false end
    local ok, cmd = pcall(reaper.AddRemoveReaScript, true, 0, panel, true)
    if not ok or not cmd or cmd == 0 then return false end
    reaper.Main_OnCommand(cmd, 0)
    return true
  end
  -- Re-running this action never shows the "ReaScript task control" dialog
  -- (REAPER 7.03+): the redirect instance exits immediately anyway, and the
  -- legacy fallback window simply restarts.
  if reaper.set_action_options then reaper.set_action_options(2) end
  if not launch_dub_panel() then reaper.defer(main) end
end
