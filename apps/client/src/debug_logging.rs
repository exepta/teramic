use bevy::{
    app::AppExit,
    ecs::system::SystemParam,
    log::{
        BoxedLayer,
        tracing_subscriber::{Layer, Registry, layer::Context},
    },
    prelude::*,
    render::renderer::RenderAdapterInfo,
    window::{PresentMode, PrimaryWindow, WindowMode},
};
use serde_json::{Value, json};
use std::{
    collections::VecDeque,
    fmt,
    fs::{self, OpenOptions},
    io::{self, BufWriter, Write},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Instant, SystemTime, UNIX_EPOCH},
};
use terra_core::GraphicsConfig;
use terra_ui::{
    AppProcessStats, DebugLogging,
    menu::{MenuPage, MenuState},
};
use tracing::{
    Event, Level,
    field::{Field, Visit},
};

const MAX_EVENTS: usize = 256;
const MAX_DETAIL_CHARS: usize = 4096;

pub(crate) fn log_layer(app: &mut App) -> Option<BoxedLayer> {
    let log = DebugLog(Arc::new(Shared {
        enabled: AtomicBool::new(false),
        events: Mutex::new(Events::default()),
        completed: Mutex::new(None),
        redact: Redaction::from_environment(),
        started: Instant::now(),
    }));
    app.insert_resource(log.clone())
        .insert_resource(Capture {
            log: log.clone(),
            session: None,
        })
        .add_systems(Last, update_capture);
    Some(Box::new(log))
}

#[derive(Clone, Resource)]
pub(crate) struct DebugLog(Arc<Shared>);

struct Shared {
    enabled: AtomicBool,
    events: Mutex<Events>,
    completed: Mutex<Option<Session>>,
    redact: Redaction,
    started: Instant,
}

#[derive(Default)]
struct Events {
    recent: VecDeque<Value>,
    discarded: u64,
}

impl Events {
    fn push(&mut self, event: Value) {
        if self.recent.len() == MAX_EVENTS {
            self.recent.pop_front();
            self.discarded += 1;
        }
        self.recent.push_back(event);
    }
}

impl Layer<Registry> for DebugLog {
    fn on_event(&self, event: &Event<'_>, _: Context<'_, Registry>) {
        let metadata = event.metadata();
        if !matches!(*metadata.level(), Level::WARN | Level::ERROR)
            || !self.0.enabled.load(Ordering::Acquire)
        {
            return;
        }
        let mut events = self
            .0
            .events
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if !self.0.enabled.load(Ordering::Acquire) {
            return;
        }
        let mut target = LogTarget::default();
        if metadata.target() == "log" {
            event.record(&mut target);
        }
        let target = target.0.as_deref().unwrap_or(metadata.target());
        let mut fields = TechnicalFields::default();
        if detailed_target(target) {
            event.record(&mut fields);
        }
        events.push(json!({
            "elapsed_ms": self.0.started.elapsed().as_millis() as u64,
            "severity": metadata.level().as_str(),
            "target": target,
            "source_line": metadata.line(),
            "message": fields.message.map(|value| self.0.redact.clean(value)),
            "error": fields.error.map(|value| self.0.redact.clean(value)),
        }));
    }
}

#[derive(Default)]
struct LogTarget(Option<String>);

impl Visit for LogTarget {
    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "log.target" {
            self.0 = Some(value.to_owned());
        }
    }

    fn record_debug(&mut self, _: &Field, _: &dyn fmt::Debug) {}
}

#[derive(Default)]
struct TechnicalFields {
    message: Option<String>,
    error: Option<String>,
}

impl Visit for TechnicalFields {
    fn record_str(&mut self, field: &Field, value: &str) {
        self.record(field, |output| output.push_str(value));
    }

    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) {
        self.record(field, |output| {
            use fmt::Write;
            let _ = write!(output, "{value:?}");
        });
    }
}

impl TechnicalFields {
    fn record(&mut self, field: &Field, write: impl FnOnce(&mut String)) {
        let field = match field.name() {
            "message" => &mut self.message,
            "error" | "err" | "reason" => &mut self.error,
            _ => return,
        };
        let mut output = String::new();
        write(&mut output);
        *field = Some(output);
    }
}

fn detailed_target(target: &str) -> bool {
    // Other application warnings contribute severity, location and counts only.
    // In particular, network, world/session and chat logs can contain player data.
    let module = target.split("::").next().unwrap_or(target);
    matches!(
        module,
        "wgpu"
            | "wgpu_core"
            | "wgpu_hal"
            | "naga"
            | "bevy_render"
            | "bevy_shader"
            | "bevy_pbr"
            | "bevy_winit"
            | "winit"
            | "terra_render"
    )
}

struct Redaction(Vec<String>);

impl Redaction {
    fn from_environment() -> Self {
        let home = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE"));
        let paths = [
            home.map(PathBuf::from),
            Some(terra_core::installation_root().to_owned()),
            Some(terra_core::config_directory()),
            Some(terra_core::menu_config_directory()),
            Some(terra_core::asset_directory()),
        ];
        let mut prefixes = Vec::new();
        for path in paths
            .into_iter()
            .flatten()
            .filter(|path| path.is_absolute())
        {
            let path = path.to_string_lossy().into_owned();
            if path.len() <= 1 {
                continue;
            }
            prefixes.extend([
                path.clone(),
                path.replace('\\', "/"),
                path.replace('\\', "\\\\"),
            ]);
        }
        prefixes.sort_unstable_by_key(|path| (std::cmp::Reverse(path.len()), path.clone()));
        prefixes.dedup();
        Self(prefixes)
    }

    fn clean(&self, mut text: String) -> String {
        for prefix in &self.0 {
            text = text.replace(prefix, "<local path>");
        }
        text.chars().take(MAX_DETAIL_CHARS).collect()
    }
}

#[derive(Resource)]
struct Capture {
    log: DebugLog,
    session: Option<Session>,
}

impl Drop for Capture {
    fn drop(&mut self) {
        // Bevy's runner owns the original world and clears it before returning.
        // Keep the last usable window metrics available even when it has closed.
        let Some(session) = self.session.take() else {
            return;
        };
        let mut completed = self
            .log
            .0
            .completed
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        *completed = Some(session);
    }
}

struct Session {
    started: Instant,
    adapter: Option<Value>,
    graphics: Option<GraphicsConfig>,
    window: Option<WindowState>,
    frames: FrameSummary,
    was_focused_and_playing: bool,
    peak_process_cpu_percent: Option<f64>,
    peak_process_rss_bytes: Option<u64>,
    peak_pending_mesh_jobs: usize,
}

impl Default for Session {
    fn default() -> Self {
        Self {
            started: Instant::now(),
            adapter: None,
            graphics: None,
            window: None,
            frames: FrameSummary::default(),
            was_focused_and_playing: false,
            peak_process_cpu_percent: None,
            peak_process_rss_bytes: None,
            peak_pending_mesh_jobs: 0,
        }
    }
}

struct WindowState {
    width: u32,
    height: u32,
    scale_factor: f32,
    mode: WindowMode,
    present_mode: PresentMode,
}

#[derive(Default)]
struct FrameSummary {
    samples: u64,
    total_ms: f64,
    worst_ms: f64,
    over_60_fps_budget: u64,
    over_100_fps_budget: u64,
}

impl FrameSummary {
    fn record(&mut self, ms: f64) {
        if !ms.is_finite() || ms <= 0.0 {
            return;
        }
        self.samples += 1;
        self.total_ms += ms;
        self.worst_ms = self.worst_ms.max(ms);
        self.over_60_fps_budget += u64::from(ms > 1000.0 / 60.0);
        self.over_100_fps_budget += u64::from(ms > 1000.0 / 100.0);
    }
}

#[derive(SystemParam)]
struct Sample<'w, 's> {
    enabled: Option<Res<'w, DebugLogging>>,
    adapter: Option<Res<'w, RenderAdapterInfo>>,
    graphics: Option<Res<'w, GraphicsConfig>>,
    window: Query<'w, 's, &'static Window, With<PrimaryWindow>>,
    menu: Option<Res<'w, MenuState>>,
    time: Res<'w, Time<Real>>,
    process: Option<Res<'w, AppProcessStats>>,
    render: Option<Res<'w, terra_render::RenderStatus>>,
}

fn update_capture(mut capture: ResMut<Capture>, sample: Sample) {
    let enabled = sample.enabled.is_some_and(|value| value.0);
    if enabled != capture.session.is_some() {
        capture.session = enabled.then(Session::default);
        let mut events = capture
            .log
            .0
            .events
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        *events = Events::default();
        capture.log.0.enabled.store(enabled, Ordering::Release);
    }
    let Some(session) = &mut capture.session else {
        return;
    };
    if let Some(adapter) = sample
        .adapter
        .filter(|value| value.is_changed() || session.adapter.is_none())
    {
        session.adapter = Some(json!({
            "name": adapter.name,
            "vendor_id": adapter.vendor,
            "device_id": adapter.device,
            "kind": format!("{:?}", adapter.device_type),
            "backend": format!("{:?}", adapter.backend),
            "driver": adapter.driver,
            "driver_info": adapter.driver_info,
            "subgroup_min_size": adapter.subgroup_min_size,
            "subgroup_max_size": adapter.subgroup_max_size,
        }));
    }
    if let Some(graphics) = sample
        .graphics
        .filter(|value| value.is_changed() || session.graphics.is_none())
    {
        session.graphics = Some((*graphics).clone());
    }
    let focused = if let Ok(window) = sample.window.single() {
        session.window = Some(WindowState {
            width: window.physical_width(),
            height: window.physical_height(),
            scale_factor: window.scale_factor(),
            mode: window.mode,
            present_mode: window.present_mode,
        });
        window.focused
    } else {
        false
    };
    let focused_and_playing = focused
        && sample
            .menu
            .is_some_and(|menu| menu.page == MenuPage::Playing);
    if focused_and_playing && session.was_focused_and_playing {
        session.frames.record(sample.time.delta_secs_f64() * 1000.0);
    }
    session.was_focused_and_playing = focused_and_playing;
    if let Some(process) = sample.process {
        if let Some(percent) = process.cpu_percent {
            session.peak_process_cpu_percent =
                Some(session.peak_process_cpu_percent.unwrap_or(0.0).max(percent));
        }
        session.peak_process_rss_bytes = session.peak_process_rss_bytes.max(process.resident_bytes);
    }
    if let Some(render) = sample.render {
        session.peak_pending_mesh_jobs = session.peak_pending_mesh_jobs.max(render.pending_jobs);
    }
}

fn hardware() -> Value {
    let mut system = sysinfo::System::new();
    system.refresh_cpu_list(sysinfo::CpuRefreshKind::nothing());
    system.refresh_memory();
    json!({
        "os": sysinfo::System::name(),
        "os_version": sysinfo::System::os_version(),
        "kernel": sysinfo::System::kernel_version(),
        "architecture": std::env::consts::ARCH,
        "cpu_model": system.cpus().first().map(|cpu| cpu.brand()),
        "logical_cores": system.cpus().len(),
        "physical_cores": sysinfo::System::physical_core_count(),
        "memory_total_bytes": system.total_memory(),
        "memory_available_bytes_at_export": system.available_memory(),
        "compute_workers": bevy::tasks::ComputeTaskPool::try_get().map(|pool| pool.thread_num()),
        "async_compute_workers": bevy::tasks::AsyncComputeTaskPool::try_get().map(|pool| pool.thread_num()),
        "io_workers": bevy::tasks::IoTaskPool::try_get().map(|pool| pool.thread_num()),
    })
}

impl DebugLog {
    pub(crate) fn finish(&self, exit: &AppExit) -> io::Result<Option<PathBuf>> {
        let Some(session) = self
            .0
            .completed
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .take()
        else {
            return Ok(None);
        };
        let events = {
            let mut events = self
                .0
                .events
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            self.0.enabled.store(false, Ordering::Release);
            std::mem::take(&mut *events)
        };
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default();
        let frame = session.frames;
        let report = json!({
            "schema_version": 1,
            "teramic_version": env!("CARGO_PKG_VERSION"),
            "export_unix_seconds": now.as_secs(),
            "duration_seconds": session.started.elapsed().as_secs_f64(),
            "exit_success": !exit.is_error(),
            "hardware": hardware(),
            "gpu": session.adapter,
            "graphics_settings": session.graphics,
            "window": session.window.map(|window| json!({
                "physical_width": window.width,
                "physical_height": window.height,
                "scale_factor": window.scale_factor,
                "mode": format!("{:?}", window.mode),
                "requested_present_mode": format!("{:?}", window.present_mode),
            })),
            "focused_gameplay_frames": {
                "samples": frame.samples,
                "average_fps": (frame.samples != 0).then(|| 1000.0 * frame.samples as f64 / frame.total_ms),
                "worst_frame_ms": (frame.samples != 0).then_some(frame.worst_ms),
                "over_60_fps_budget": frame.over_60_fps_budget,
                "over_100_fps_budget": frame.over_100_fps_budget,
            },
            "peak_process_cpu_percent": session.peak_process_cpu_percent,
            "peak_process_rss_bytes": session.peak_process_rss_bytes,
            "peak_pending_mesh_jobs": session.peak_pending_mesh_jobs,
            "discarded_older_events": events.discarded,
            "warnings_and_errors": events.recent,
        });
        let file = format!(
            "teramic-debug-{}-{}.log",
            now.as_millis(),
            std::process::id()
        );
        write_report(
            &terra_core::config_directory().join("diagnostics"),
            &file,
            &report,
        )
        .map(Some)
    }
}

fn write_report(directory: &Path, name: &str, report: &Value) -> io::Result<PathBuf> {
    fs::create_dir_all(directory)?;
    let path = directory.join(name);
    let mut options = OpenOptions::new();
    options.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut writer = BufWriter::new(options.open(&path)?);
    let written = (|| {
        serde_json::to_writer_pretty(&mut writer, report)?;
        writer.write_all(b"\n")?;
        writer.flush()?;
        writer.get_ref().sync_all()
    })();
    drop(writer);
    if let Err(error) = written {
        let _ = fs::remove_file(&path);
        return Err(error);
    }
    Ok(path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use bevy::log::tracing_subscriber::prelude::*;

    #[test]
    fn capture_is_optional_bounded_and_excludes_private_event_fields() {
        let mut app = App::new();
        app.init_resource::<Time<Real>>()
            .init_resource::<DebugLogging>();
        let layer = log_layer(&mut app).unwrap();
        let log = app.world().resource::<DebugLog>().clone();
        let _subscriber = tracing::subscriber::set_default(Registry::default().with(layer));
        tracing::warn!(target: "wgpu", "not armed");
        assert!(log.0.events.lock().unwrap().recent.is_empty());
        app.world_mut().resource_mut::<DebugLogging>().0 = true;
        app.update();
        for _ in 0..MAX_EVENTS {
            tracing::warn!(target: "bevy_render::renderer", "Driver warning");
        }
        tracing::error!(
            target: "terra_network::server",
            token = "test-token",
            "private session details"
        );
        tracing::error!(
            target: "bevy_render::renderer",
            error = "shader did not compile",
            player = "test-player",
            "Pipeline preparation failed"
        );
        {
            let events = log.0.events.lock().unwrap();
            assert_eq!(events.recent.len(), MAX_EVENTS);
            assert_eq!(events.discarded, 2);
            let private = &events.recent[MAX_EVENTS - 2];
            assert_eq!(private["target"], "terra_network::server");
            assert!(private["message"].is_null());
            assert!(!private.to_string().contains("test-token"));
            let renderer = events.recent.back().unwrap();
            assert_eq!(renderer["error"], "shader did not compile");
            assert!(!renderer.to_string().contains("test-player"));
        }
        app.world_mut().resource_mut::<DebugLogging>().0 = false;
        app.update();
        drop(app);
        assert!(log.finish(&AppExit::Success).unwrap().is_none());
    }

    #[test]
    fn world_drop_retains_last_window_and_focused_frame_samples() {
        let mut app = App::new();
        app.init_resource::<Time<Real>>()
            .insert_resource(DebugLogging(true))
            .insert_resource(MenuState {
                page: MenuPage::Playing,
                ..default()
            });
        log_layer(&mut app);
        let log = app.world().resource::<DebugLog>().clone();
        let window = app
            .world_mut()
            .spawn((Window::default(), PrimaryWindow))
            .id();
        app.update();
        app.world_mut()
            .resource_mut::<Time<Real>>()
            .advance_by(std::time::Duration::from_millis(25));
        app.update();
        app.world_mut().despawn(window);
        app.update();
        drop(app);
        let session = log.0.completed.lock().unwrap().take().unwrap();
        assert!(session.window.is_some());
        assert_eq!(session.frames.samples, 1);
        assert_eq!(session.frames.worst_ms, 25.0);
        assert_eq!(session.frames.over_60_fps_budget, 1);
        assert_eq!(session.frames.over_100_fps_budget, 1);
    }
}
