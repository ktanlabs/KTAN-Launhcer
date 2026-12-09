//! TouchController for Horizon and NCLR: Bedrock-style touch controls.
//!
//! The mod draws its own controls over the HUD and claims the fingers that land
//! on them; the engine's built-in touch layout never answers the same finger, so
//! the look drag, the hotbar taps and the buttons a player keeps visible stay
//! the game's own.
//!
//! A preset ([`model`]) says which widgets exist, what they do and when a layer
//! shows; [`input`] turns fingers into effects, [`render`] paints the widgets and
//! [`ui`] is the mod's own screen for changing all of it. This file is the wiring:
//! the hooks, the host calls and the preset files.
use mod_api::{
    CameraType, ClientHost, ClientTickPreEvent, Flow, GuiRenderPostEvent, Hooks, HudMode,
    MovementInputEvent, Registrar, RegistrationContext, ScreenCharTypedPreEvent,
    ScreenKeyPressedPreEvent, ScreenMouseButtonPressedPreEvent, ScreenMouseButtonReleasedPreEvent,
    ScreenMouseDraggedPreEvent, ScreenRenderPostEvent, Text, TouchInputEvent,
};
use std::collections::HashMap;
use std::sync::{Mutex, MutexGuard};

mod input;
mod json;
mod model;
mod render;
mod ui;

use input::{Effect, Phase, Runtime};
use model::{Condition, ControlStyle, Kind, Layout, MoveMethod};
use ui::{Command, Screen};

/// This mod's id: its data folder and its package name.
const ID: &str = "touch_controller";

/// Where the active preset's name and the custom presets live, under the mod's
/// data folder.
const STATE_FILE: &str = "state.json";
const PRESETS_FOLDER: &str = "presets";

struct Inner {
    /// The built-in presets, then the player's own.
    presets: Vec<Layout>,
    current: usize,
    screen: Screen,
    runtime: Runtime,
    /// A finger has landed: this is a touch screen.
    touch_seen: bool,
    loaded: bool,
    /// The press the next frame draws with, in GUI pixels.
    press: Option<[f32; 2]>,
    /// The pointer is down, so a slider follows it.
    pointer_down: bool,
    /// The GUI size the last screen frame drew at, to turn a click into a fraction.
    gui_size: [f32; 2],
    /// The screen asked to close; the next tick closes it.
    close_requested: bool,
    /// A tap that may become a "tap to interact" attack.
    tap: Option<Tap>,
    /// Widget icons, resolved once per id.
    icons: HashMap<String, Option<mod_api::ItemKey>>,
}

/// A finger that might be a tap on the world.
#[derive(Clone, Copy)]
struct Tap {
    id: u64,
    at: [f32; 2],
    started_ms: u64,
}

impl Inner {
    fn layout(&self) -> &Layout {
        self.presets
            .get(self.current)
            .unwrap_or(&self.presets[0])
    }

    fn layout_mut(&mut self) -> &mut Layout {
        let index = self.current.min(self.presets.len().saturating_sub(1));
        &mut self.presets[index]
    }

    fn builtin_count() -> usize {
        Layout::builtin().len()
    }
}

/// The mod.
pub struct TouchController {
    inner: Mutex<Inner>,
}

impl Default for TouchController {
    fn default() -> Self {
        Self::new()
    }
}

impl TouchController {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(Inner {
                presets: Layout::builtin(),
                current: 0,
                screen: Screen::default(),
                runtime: Runtime::default(),
                touch_seen: false,
                loaded: false,
                press: None,
                pointer_down: false,
                gui_size: [1.0, 1.0],
                close_requested: false,
                tap: None,
                icons: HashMap::new(),
            }),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Reads the presets and the active one, once.
    fn load(&self, host: &dyn ClientHost) {
        let mut inner = self.lock();
        if inner.loaded {
            return;
        }
        inner.loaded = true;
        for name in list_files(host, PRESETS_FOLDER) {
            if !name.ends_with(".json") {
                continue;
            }
            let Some(text) = read_file(host, &format!("{PRESETS_FOLDER}/{name}")) else {
                continue;
            };
            if let Some(preset) = Layout::parse(&text) {
                inner.presets.push(preset);
            }
        }
        if let Some(text) = read_file(host, STATE_FILE)
            && let Ok(value) = json::parse(&text)
            && let Some(name) = value.get("preset").and_then(|value| value.as_str())
            && let Some(index) = inner
                .presets
                .iter()
                .position(|preset| preset.name == name)
        {
            inner.current = index;
        }
    }

    fn save_state(&self, host: &dyn ClientHost) {
        let name = {
            let inner = self.lock();
            inner.layout().name.clone()
        };
        let text = json::write(&json::object([("preset", json::text(&name))]));
        write_file(host, STATE_FILE, &text);
    }

    /// Saves the current preset as a new custom one.
    fn save_preset(&self, host: &dyn ClientHost) {
        let (copy, name) = {
            let mut inner = self.lock();
            let layout = inner.layout().clone();
            let names: Vec<String> = inner.presets.iter().map(|p| p.name.clone()).collect();
            let name = unique_name(&layout.name, |candidate| {
                names.iter().any(|taken| taken == candidate)
            });
            let mut copy = layout;
            copy.name = name.clone();
            (copy, name)
        };
        let text = copy.to_text();
        let path = format!("{PRESETS_FOLDER}/{}.json", file_name(&name));
        if write_file(host, &path, &text) {
            {
                let mut inner = self.lock();
                inner.presets.push(copy);
                inner.current = inner.presets.len() - 1;
                inner.screen.message = format!("Saved {name}");
            }
            self.save_state(host);
        } else {
            self.lock().screen.message = "Could not save the preset".to_owned();
        }
    }

    fn delete_preset(&self, host: &dyn ClientHost) {
        let removed = {
            let mut inner = self.lock();
            if inner.current < Inner::builtin_count() {
                inner.screen.message = "Built-in presets cannot be deleted".to_owned();
                return;
            }
            let current = inner.current;
            let preset = inner.presets.remove(current);
            inner.current = 0;
            inner.screen.message = format!("Deleted {}", preset.name);
            preset
        };
        // The API has no delete: an empty file does not parse, and loading skips it.
        write_file(
            host,
            &format!("{PRESETS_FOLDER}/{}.json", file_name(&removed.name)),
            "",
        );
        self.save_state(host);
    }

    /// Runs what a finger asked for.
    fn run(host: &mut dyn ClientHost, effects: Vec<Effect>) {
        for effect in effects {
            match effect {
                Effect::Hold(mapping, down) => {
                    let _ = host.set_mapping_down(mapping, down);
                }
                Effect::Click(mapping) => {
                    let _ = host.click_mapping(mapping);
                }
                Effect::Chat => {
                    let _ = host.open_chat("");
                }
                Effect::Menu => {
                    host.mod_screen_open(ID);
                }
                Effect::HideHud => {
                    let next = match host.hud_mode() {
                        HudMode::AllVisible => HudMode::NoHud,
                        HudMode::NoHud => HudMode::AllHidden,
                        _ => HudMode::AllVisible,
                    };
                    host.set_hud_mode(next);
                }
                Effect::Perspective => {
                    let next = match host.camera_type() {
                        CameraType::FirstPerson => CameraType::ThirdPersonBack,
                        CameraType::ThirdPersonBack => CameraType::ThirdPersonFront,
                        CameraType::ThirdPersonFront => CameraType::FirstPerson,
                    };
                    host.set_camera_type(next);
                }
                Effect::Inventory => {
                    host.open_inventory();
                }
                Effect::SwapHands => {
                    let _ = host.click_mapping("key.swapOffhand");
                }
                Effect::Drop => {
                    let _ = host.click_mapping("key.drop");
                }
                Effect::Command(command) => {
                    let _ = host.send_chat(&command);
                }
                Effect::Disconnect => {
                    let _ = host.disconnect(None);
                }
            }
        }
    }

    fn edit_selected(&self, edit: impl FnOnce(&mut model::Widget)) {
        let mut inner = self.lock();
        let Some((layer, index)) = inner.screen.selection else {
            return;
        };
        let current = inner.current;
        if let Some(widget) = inner.presets[current]
            .layers
            .get_mut(layer)
            .and_then(|entry| entry.widgets.get_mut(index))
        {
            edit(widget);
        }
    }

    /// Applies what the screen asked for.
    fn apply(&self, host: &dyn ClientHost, commands: Vec<Command>) {
        let mut dirty = false;
        for command in commands {
            match command {
                Command::Close => {
                    // The screen hooks see the host read-only: the close runs on
                    // the next tick, which has the writable one.
                    self.lock().close_requested = true;
                }
                Command::SetMoveMethod(method) => {
                    self.lock().layout_mut().options.move_method = method;
                    dirty = true;
                }
                Command::SetControlStyle(style) => {
                    self.lock().layout_mut().options.control_style = style;
                    dirty = true;
                }
                Command::SetSprintPlacement(placement) => {
                    self.lock().layout_mut().options.sprint_button = placement;
                    dirty = true;
                }
                Command::SetTextureSet(set) => {
                    self.lock().layout_mut().options.texture_set = set;
                    dirty = true;
                }
                Command::SetScale(value) => {
                    self.lock().layout_mut().options.scale = value;
                    dirty = true;
                }
                Command::SetOpacity(value) => {
                    self.lock().layout_mut().options.opacity = value;
                    dirty = true;
                }
                Command::SetDeadzone(value) => {
                    self.lock().layout_mut().options.deadzone = value;
                    dirty = true;
                }
                Command::SetLeftHanded(on) => {
                    self.lock().layout_mut().options.left_handed = on;
                    dirty = true;
                }
                Command::SetHoldTicks(value) => {
                    self.lock().layout_mut().options.hold_detect_ticks = value.max(0) as u32;
                    dirty = true;
                }
                Command::SetHoldThreshold(value) => {
                    self.lock().layout_mut().options.hold_detect_threshold = value;
                    dirty = true;
                }
                Command::SetCreativeTicks(value) => {
                    self.lock().layout_mut().options.creative_break_hold_ticks = value.max(0) as u32;
                    dirty = true;
                }
                Command::SetDoubleMs(value) => {
                    self.lock().layout_mut().options.double_click_ms = value.max(80) as u32;
                    dirty = true;
                }
                Command::Select(at) => self.lock().screen.selection = at,
                Command::AddWidget(kind) => {
                    let mut inner = self.lock();
                    let layer = inner
                        .screen
                        .layer
                        .min(inner.layout().layers.len().saturating_sub(1));
                    let current = inner.current;
                    inner.presets[current].layers[layer]
                        .widgets
                        .push(model::Widget::new(kind));
                    let index = inner.presets[current].layers[layer].widgets.len() - 1;
                    inner.screen.selection = Some((layer, index));
                    drop(inner);
                    dirty = true;
                }
                Command::DeleteSelected => {
                    let mut inner = self.lock();
                    if let Some((layer, index)) = inner.screen.selection {
                        let current = inner.current;
                        if inner.presets[current]
                            .layers
                            .get(layer)
                            .is_some_and(|entry| index < entry.widgets.len())
                        {
                            inner.presets[current].layers[layer]
                                .widgets
                                .remove(index);
                        }
                        inner.screen.selection = None;
                    }
                    dirty = true;
                }
                Command::DuplicateSelected => {
                    let mut inner = self.lock();
                    if let Some((layer, index)) = inner.screen.selection {
                        let current = inner.current;
                        if let Some(copy) = inner.presets[current]
                            .layers
                            .get(layer)
                            .and_then(|entry| entry.widgets.get(index))
                            .cloned()
                        {
                            let mut copy = copy;
                            copy.cx = (copy.cx + 0.06).min(0.95);
                            copy.cy = (copy.cy + 0.06).min(0.95);
                            inner.presets[current].layers[layer].widgets.push(copy);
                        }
                    }
                    dirty = true;
                }
                Command::SetAction(_) => {
                    self.edit_selected(|widget| widget.action = ui::next_action(&widget.action));
                    dirty = true;
                }
                Command::NextAnchor => {
                    self.edit_selected(|widget| widget.anchor = ui::next_anchor(widget.anchor));
                    dirty = true;
                }
                Command::Snap => {
                    let aspect = {
                        let inner = self.lock();
                        inner.gui_size[0].max(1.0) / inner.gui_size[1].max(1.0)
                    };
                    let mut inner = self.lock();
                    if let Some((layer, index)) = inner.screen.selection {
                        let current = inner.current;
                        if let Some(widget) = inner.presets[current]
                            .layers
                            .get_mut(layer)
                            .and_then(|entry| entry.widgets.get_mut(index))
                        {
                            widget.snap(aspect);
                        }
                    }
                    dirty = true;
                }
                Command::Nudge(dx, dy) => {
                    let mut inner = self.lock();
                    if let Some((layer, index)) = inner.screen.selection {
                        let current = inner.current;
                        if let Some(widget) = inner.presets[current]
                            .layers
                            .get_mut(layer)
                            .and_then(|entry| entry.widgets.get_mut(index))
                            && !widget.lock
                        {
                            widget.cx = (widget.cx + dx).clamp(0.0, 1.0);
                            widget.cy = (widget.cy + dy).clamp(0.0, 1.0);
                        }
                    }
                    dirty = true;
                }
                Command::Resize(factor) => {
                    self.edit_selected(|widget| {
                        widget.size = (widget.size * factor).clamp(0.03, 0.4);
                    });
                    dirty = true;
                }
                Command::SetWidgetOpacity(value) => {
                    self.edit_selected(|widget| widget.opacity = value.clamp(0.1, 1.0));
                    dirty = true;
                }
                Command::NextTexture => {
                    self.edit_selected(|widget| widget.texture = ui::next_texture(&widget.texture));
                    dirty = true;
                }
                Command::NextActive => {
                    self.edit_selected(|widget| widget.active = ui::next_active(widget.active));
                    dirty = true;
                }
                Command::ToggleLock => {
                    self.edit_selected(|widget| widget.lock = !widget.lock);
                    dirty = true;
                }
                Command::SetText(text) => {
                    self.edit_selected(|widget| widget.text = text.clone());
                    dirty = true;
                }
                Command::SetItem(text) => {
                    self.edit_selected(|widget| widget.item = text.clone());
                    dirty = true;
                }
                Command::NextLayerCondition => {
                    let mut inner = self.lock();
                    let layer = inner.screen.layer;
                    let current = inner.current;
                    if let Some(entry) = inner.presets[current].layers.get_mut(layer) {
                        entry.condition = ui::next_condition(&entry.condition);
                    }
                    dirty = true;
                }
                Command::AddLayer => {
                    let mut inner = self.lock();
                    let current = inner.current;
                    let index = inner.presets[current].layers.len();
                    inner.presets[current].layers.push(model::Layer {
                        name: format!("Layer {}", index + 1),
                        condition: Condition::Always,
                        widgets: Vec::new(),
                    });
                    inner.screen.layer = index;
                    dirty = true;
                }
                Command::DeleteLayer => {
                    let mut inner = self.lock();
                    let layer = inner.screen.layer;
                    let current = inner.current;
                    if inner.presets[current].layers.len() > 1 {
                        inner.presets[current].layers.remove(layer);
                        inner.screen.layer = 0;
                    }
                    dirty = true;
                }
                Command::SelectLayer(index) => self.lock().screen.layer = index,
                Command::SelectPreset(index) => {
                    {
                        let mut inner = self.lock();
                        inner.current = index.min(inner.presets.len() - 1);
                        inner.screen.layer = 0;
                        inner.screen.selection = None;
                    }
                    self.save_state(host);
                }
                Command::SavePreset => self.save_preset(host),
                Command::DeletePreset => self.delete_preset(host),
            }
        }
        if dirty {
            // A custom preset keeps its edits as they are made, so a crash or a
            // quit does not lose a layout; a built-in one stays in memory.
            let custom = {
                let inner = self.lock();
                inner.current >= Inner::builtin_count()
            };
            if custom {
                let (name, text) = {
                    let inner = self.lock();
                    let layout = inner.layout();
                    (layout.name.clone(), layout.to_text())
                };
                write_file(
                    host,
                    &format!("{PRESETS_FOLDER}/{}.json", file_name(&name)),
                    &text,
                );
            }
        }
    }

    /// The label a widget draws.
    fn label(host: &dyn ClientHost, widget: &model::Widget) -> String {
        if !widget.text.is_empty() {
            return widget.text.clone();
        }
        host.translate(widget.kind.label_key())
            .unwrap_or_else(|| widget.kind.short_label().to_owned())
    }

    /// The icon a custom button draws.
    fn icon(&self, host: &dyn ClientHost, id: &str) -> Option<mod_api::ItemKey> {
        if id.is_empty() {
            return None;
        }
        if let Some(known) = self.lock().icons.get(id) {
            return *known;
        }
        let key = mod_api::Identifier::parse(id)
            .ok()
            .and_then(|identifier| host.item_key(&identifier));
        self.lock().icons.insert(id.to_owned(), key);
        key
    }

    fn measure(host: &dyn ClientHost, text: &str) -> f32 {
        host.text_width(&Text::literal(text))
            .ok()
            .map_or(text.chars().count() as f32 * 6.0, |width| width as f32)
    }
}

#[mod_api::horizon_mod]
impl Hooks for TouchController {
    fn register(&self, _registrar: &mut dyn Registrar, _cx: &RegistrationContext) {}

    fn client_tick_pre(&self, host: &mut dyn ClientHost, _event: &mut ClientTickPreEvent) {
        if !host.on(ID) {
            return;
        }
        if !host.playing() {
            let effects = {
                let mut inner = self.lock();
                let layout = inner.layout().clone();
                inner.tap = None;
                inner.runtime.release_all(&layout)
            };
            Self::run(host, effects);
            return;
        }
        self.load(host);
        if std::mem::take(&mut self.lock().close_requested) {
            host.mod_screen_close(ID);
        }
        let effects = {
            let mut inner = self.lock();
            let layout = inner.layout().clone();
            inner.runtime.tick(&layout, host.millis())
        };
        Self::run(host, effects);
    }

    fn touch_input(&self, host: &mut dyn ClientHost, event: &mut TouchInputEvent) -> Flow {
        if !host.on(ID) || !host.playing() {
            return Flow::Continue;
        }
        self.load(host);
        let aspect = event.surface[0].max(1) as f32 / event.surface[1].max(1) as f32;
        let phase = Phase::from_i32(event.phase);
        let now = host.millis();
        let (claimed, effects, style) = {
            let mut inner = self.lock();
            inner.touch_seen = true;
            let layout = inner.layout().clone();
            let visible = layout.visible(|_| true);
            let (claimed, effects) =
                inner
                    .runtime
                    .touch(&layout, &visible, event.id, phase, event.point, aspect, now);
            (claimed, effects, layout.options.control_style)
        };
        if claimed {
            event.cancelled = true;
            Self::run(host, effects);
            return Flow::Continue;
        }
        // A tap on the world, with "tap to interact" on, is an attack.
        if style == ControlStyle::Click {
            match phase {
                Phase::Down => {
                    self.lock().tap = Some(Tap {
                        id: event.id,
                        at: event.point,
                        started_ms: now,
                    });
                }
                Phase::Up => {
                    let tap = self.lock().tap.take();
                    if let Some(tap) = tap
                        && tap.id == event.id
                        && now.saturating_sub(tap.started_ms) < 250
                    {
                        let moved = (event.point[0] - tap.at[0]).abs()
                            + (event.point[1] - tap.at[1]).abs();
                        if moved < 0.02 {
                            event.cancelled = true;
                            Self::run(host, vec![Effect::Click("key.attack")]);
                        }
                    }
                }
                _ => {}
            }
        }
        Flow::Continue
    }

    fn movement_input(&self, host: &dyn ClientHost, event: &mut MovementInputEvent) {
        if !host.on(ID) || !host.playing() {
            return;
        }
        let (movement, mode, sprint) = {
            let inner = self.lock();
            let layout = inner.layout().resolved();
            let sprint = inner.runtime.held().iter().any(|at| {
                layout
                    .widget(*at)
                    .is_some_and(|widget| widget.kind == Kind::Sprint)
            });
            (inner.runtime.movement(), layout.options.move_method, sprint)
        };
        if sprint {
            event.sprint = true;
        }
        let Some([forward, strafe]) = movement else {
            return;
        };
        if forward == 0.0 && strafe == 0.0 {
            return;
        }
        if mode == MoveMethod::Dpad {
            event.forward_key = forward > 0.5;
            event.backward_key = forward < -0.5;
            event.right_key = strafe > 0.5;
            event.left_key = strafe < -0.5;
        } else {
            event.forward = forward;
            event.strafe = strafe;
        }
    }

    fn gui_render_post(&self, host: &dyn ClientHost, event: &mut GuiRenderPostEvent<'_>) {
        if !host.on(ID) || !host.playing() || host.mod_screen() == Some(ID) {
            return;
        }
        let (seen, layout, held, stick, stick_target, selection) = {
            let inner = self.lock();
            (
                inner.touch_seen,
                inner.layout().resolved(),
                inner.runtime.held().to_vec(),
                inner.runtime.stick(),
                inner.runtime.stick_target(),
                inner.screen.selection,
            )
        };
        if !seen {
            return;
        }
        let visible = layout.visible(|condition| condition_holds(host, condition));
        let label = |widget: &model::Widget| Self::label(host, widget);
        let measure = |text: &str| Self::measure(host, text);
        let icon = |id: &str| self.icon(host, id);
        render::draw(
            event.batch,
            &layout,
            &visible,
            &render::View {
                held: &held,
                stick,
                stick_target,
                opacity: 1.0,
                selection,
                editing: false,
                label: &label,
                measure: &measure,
                icon: &icon,
            },
        );
    }

    fn screen_render_post(&self, host: &dyn ClientHost, event: &mut ScreenRenderPostEvent<'_>) {
        if host.mod_screen() != Some(ID) {
            return;
        }
        let (press, pointer_down, layout, presets, held, stick, stick_target, selection, editing_tab) = {
            let inner = self.lock();
            (
                inner.press,
                inner.pointer_down,
                inner.layout().resolved(),
                inner.presets.clone(),
                inner.runtime.held().to_vec(),
                inner.runtime.stick(),
                inner.runtime.stick_target(),
                inner.screen.selection,
                inner.screen.tab == ui::Tab::Layout,
            )
        };
        event
            .draw
            .fill([0.0, 0.0, event.draw.size()[0], event.draw.size()[1]], 0xB000_0000);
        let mouse = event.screen.mouse;
        let measure = |text: &str| Self::measure(host, text);
        let commands = {
            let mut inner = self.lock();
            inner.gui_size = event.draw.size();
            let screen = &mut inner.screen;
            screen.frame(event.draw, &layout, &presets, mouse, press.is_some(), pointer_down, &measure)
        };
        {
            let mut inner = self.lock();
            inner.press = None;
        }
        self.apply(host, commands);
        if editing_tab {
            let visible = layout.visible(|condition| condition_holds(host, condition));
            let label = |widget: &model::Widget| Self::label(host, widget);
            let icon = |id: &str| self.icon(host, id);
            render::draw(
                event.draw,
                &layout,
                &visible,
                &render::View {
                    held: &held,
                    stick,
                    stick_target,
                    opacity: 1.0,
                    selection,
                    editing: true,
                    label: &label,
                    measure: &measure,
                    icon: &icon,
                },
            );
        }
    }

    fn screen_mouse_button_pressed_pre(
        &self,
        host: &dyn ClientHost,
        event: &mut ScreenMouseButtonPressedPreEvent<'_>,
    ) -> Flow {
        if host.mod_screen() != Some(ID) {
            return Flow::Continue;
        }
        if event.button != 0 {
            event.cancelled = true;
            return Flow::Continue;
        }
        let mouse = event.screen.mouse;
        let (width, height) = {
            let inner = self.lock();
            (inner.gui_size[0].max(1.0), inner.gui_size[1].max(1.0))
        };
        let point = [mouse[0] / width, mouse[1] / height];
        let editing = self.lock().screen.tab == ui::Tab::Layout;
        if editing {
            let layout = self.lock().layout().resolved();
            if let Some(at) = layout.widget_at(point, width / height, |_| true) {
                let mut inner = self.lock();
                inner.screen.selection = Some(at);
                inner.screen.start_drag(Some(at));
                drop(inner);
                event.cancelled = true;
                return Flow::Continue;
            }
        }
        {
            let mut inner = self.lock();
            inner.press = None;
            inner.pointer_down = true;
            inner.screen.begin_press(point);
        }
        event.cancelled = true;
        Flow::Continue
    }

    fn screen_mouse_button_released_pre(
        &self,
        host: &dyn ClientHost,
        _event: &mut ScreenMouseButtonReleasedPreEvent<'_>,
    ) -> Flow {
        if host.mod_screen() != Some(ID) {
            return Flow::Continue;
        }
        {
            let mut inner = self.lock();
            inner.screen.end_drag();
            inner.pointer_down = false;
            let (width, height) = (inner.gui_size[0].max(1.0), inner.gui_size[1].max(1.0));
            let cursor = host.cursor();
            let at = [cursor[0] / width, cursor[1] / height];
            inner.press = inner.screen.end_press(at);
        }
        event.cancelled = true;
        Flow::Continue
    }

    fn screen_mouse_dragged_pre(
        &self,
        host: &dyn ClientHost,
        event: &mut ScreenMouseDraggedPreEvent<'_>,
    ) -> Flow {
        if host.mod_screen() != Some(ID) {
            return Flow::Continue;
        }
        let (width, height) = {
            let inner = self.lock();
            (inner.gui_size[0].max(1.0), inner.gui_size[1].max(1.0))
        };
        let delta = [event.delta[0] / width, event.delta[1] / height];
        let commands = {
            let mut inner = self.lock();
            inner.screen.note_drag(delta);
            inner.screen.drag(delta)
        };
        if commands.is_empty() {
            return Flow::Continue;
        }
        self.apply(host, commands);
        event.cancelled = true;
        Flow::Continue
    }

    fn screen_char_typed_pre(
        &self,
        host: &dyn ClientHost,
        event: &mut ScreenCharTypedPreEvent<'_>,
    ) -> Flow {
        if host.mod_screen() != Some(ID) {
            return Flow::Continue;
        }
        let commands = self.lock().screen.typed(event.c);
        if commands.is_empty() {
            return Flow::Continue;
        }
        self.apply(host, commands);
        event.cancelled = true;
        Flow::Continue
    }

    fn screen_key_pressed_pre(
        &self,
        host: &dyn ClientHost,
        event: &mut ScreenKeyPressedPreEvent<'_>,
    ) -> Flow {
        if host.mod_screen() != Some(ID) {
            return Flow::Continue;
        }
        let commands = self.lock().screen.key(event.key);
        if commands.is_empty() {
            return Flow::Continue;
        }
        self.apply(host, commands);
        event.cancelled = true;
        Flow::Continue
    }
}

/// Whether a layer's condition holds right now.
fn condition_holds(host: &dyn ClientHost, condition: &Condition) -> bool {
    match condition {
        Condition::Always => true,
        Condition::Never => false,
        Condition::OnGround => on_ground(host) == Some(true),
        Condition::NotOnGround => on_ground(host) == Some(false),
        // The mod API exposes no flight state and no game mode to a client
        // mod, so a layer that asks either is never shown; the editor says so.
        Condition::Flying | Condition::CanFly => false,
        Condition::HoldingItem => false,
        Condition::BlockSelected => host.raycast(4.5).is_some(),
        Condition::EntitySelected => host.targeting().entity.is_some(),
        Condition::All(items) => items.iter().all(|item| condition_holds(host, item)),
        Condition::Any(items) => items.iter().any(|item| condition_holds(host, item)),
        Condition::Not(inner) => !condition_holds(host, inner),
    }
}

/// Whether the player stands on the ground.
///
/// A client mod has no read for the player's own state (the host's entity and
/// player facts are the server's): a layer that asks for one of those stays
/// hidden, and the editor's Layers page says which conditions this build
/// answers. The two that do work are the crosshair's own: a block or an entity
/// under it.
fn on_ground(_host: &dyn ClientHost) -> Option<bool> {
    None
}

fn read_file(host: &dyn ClientHost, path: &str) -> Option<String> {
    let path = mod_api::ConfigPath::new(path).ok()?;
    let bytes = host.data_files().read(&path).ok()?;
    String::from_utf8(bytes).ok()
}

fn write_file(host: &dyn ClientHost, path: &str, text: &str) -> bool {
    let Ok(path) = mod_api::ConfigPath::new(path) else {
        return false;
    };
    host.data_files().write(&path, text.as_bytes()).is_ok()
}

fn list_files(host: &dyn ClientHost, folder: &str) -> Vec<String> {
    let Ok(path) = mod_api::ConfigPath::new(folder) else {
        return Vec::new();
    };
    host.data_files()
        .list(&path, None, 256)
        .map(|entries| entries.into_iter().map(|entry| entry.name).collect())
        .unwrap_or_default()
}

/// A file name a preset name turns into.
fn file_name(name: &str) -> String {
    let mut out = String::new();
    for character in name.chars() {
        if character.is_ascii_alphanumeric() {
            out.push(character.to_ascii_lowercase());
        } else if matches!(character, '-' | '_' | ' ') {
            out.push('_');
        }
    }
    let out = out.trim_matches('_').to_owned();
    if out.is_empty() { "preset".to_owned() } else { out }
}

/// A name no preset in the list already has.
fn unique_name(base: &str, taken: impl Fn(&str) -> bool) -> String {
    if !taken(base) {
        return base.to_owned();
    }
    for index in 2..1000 {
        let candidate = format!("{base} {index}");
        if !taken(&candidate) {
            return candidate;
        }
    }
    format!("{base} copy")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preset_file_names_are_portable() {
        assert_eq!(file_name("Default"), "default");
        assert_eq!(file_name("My Preset!"), "my_preset");
        assert_eq!(file_name("///"), "preset");
    }

    #[test]
    fn a_saved_preset_gets_a_name_that_is_its_own() {
        let taken = |name: &str| name == "Default";
        assert_eq!(unique_name("Default", taken), "Default 2");
        assert_eq!(unique_name("Other", taken), "Other");
    }
}
