//! The mod's own screen: the settings, the layout editor, presets and layers.
//!
//! The screen is drawn and clicked through the game's screen hooks, so it works
//! on a phone exactly as it does with a mouse: while it is open the engine hands
//! a finger to the screen as a click, which is how the editor's dragging works
//! on a touch screen.
//!
//! Nothing here changes the preset itself: the screen hands back [`Command`]s
//! and the mod applies them, so what a click means is testable without a game.
use crate::model::{
    Action, ActiveTexture, Anchor, Condition, ControlStyle, Kind, Layout, MoveMethod, SprintPlacement,
    Texture, TextureSet, Widget,
};
use mod_api::DrawContext;

/// The screen's pages, as the upstream mod names them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Tab {
    #[default]
    General,
    Layout,
    Presets,
    Layers,
    About,
}

impl Tab {
    pub const ALL: [Self; 5] = [Self::General, Self::Layout, Self::Presets, Self::Layers, Self::About];

    fn label(self) -> &'static str {
        match self {
            Self::General => "General",
            Self::Layout => "Layout",
            Self::Presets => "Presets",
            Self::Layers => "Layers",
            Self::About => "About",
        }
    }
}

/// What the screen asks the mod to do.
#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    SetMoveMethod(MoveMethod),
    SetControlStyle(ControlStyle),
    SetSprintPlacement(SprintPlacement),
    SetTextureSet(TextureSet),
    SetScale(f32),
    SetOpacity(f32),
    SetDeadzone(f32),
    SetLeftHanded(bool),
    SetHoldTicks(i32),
    SetHoldThreshold(f32),
    SetCreativeTicks(i32),
    SetDoubleMs(i32),
    Select(Option<(usize, usize)>),
    AddWidget(Kind),
    DeleteSelected,
    DuplicateSelected,
    SetAction(usize),
    NextAnchor,
    Snap,
    Nudge(f32, f32),
    Resize(f32),
    SetWidgetOpacity(f32),
    NextTexture,
    NextActive,
    ToggleLock,
    SetText(String),
    SetItem(String),
    NextLayerCondition,
    AddLayer,
    DeleteLayer,
    SelectLayer(usize),
    SelectPreset(usize),
    SavePreset,
    DeletePreset,
    Close,
}

/// The text a field is editing.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Field {
    Text,
    Item,
    Command,
}

/// The screen's own state.
#[derive(Default)]
pub struct Screen {
    pub tab: Tab,
    pub selection: Option<(usize, usize)>,
    pub layer: usize,
    pub preset: usize,
    pub message: String,
    field: Option<(Field, String)>,
    slider: Option<&'static str>,
    dragging: Option<(usize, usize)>,
    widget_page: usize,
    layer_page: usize,
    preset_page: usize,
    /// Where the last frame put each widget, for dragging: surface fractions.
    pub placed: Vec<((usize, usize), [f32; 4])>,
    pub card: [f32; 4],
    /// Where the finger went down, and how far it has moved since.
    press_origin: Option<[f32; 2]>,
    press_distance: f32,
}

impl Screen {
    pub fn open(&mut self) {
        self.tab = Tab::General;
        self.message.clear();
        self.field = None;
        self.dragging = None;
        self.press_origin = None;
        self.press_distance = 0.0;
    }

    /// A finger went down: a button acts on the lift, not on the press, so a
    /// drag that starts on a button does not open it.
    pub fn begin_press(&mut self, at: [f32; 2]) {
        self.press_origin = Some(at);
        self.press_distance = 0.0;
    }

    /// A finger moved while down. A short wobble still counts as a tap.
    pub fn note_drag(&mut self, delta: [f32; 2]) {
        if self.press_origin.is_some() {
            self.press_distance += delta[0].hypot(delta[1]);
        }
    }

    /// The finger lifted: a click only when it did not drag.
    pub fn end_press(&mut self, at: [f32; 2]) -> Option<[f32; 2]> {
        let origin = self.press_origin.take();
        let moved = self.press_distance > 0.012;
        self.press_distance = 0.0;
        if origin.is_some() && !moved { Some(at) } else { None }
    }

    /// The field being typed into, if one is.
    pub fn typing(&self) -> bool {
        self.field.is_some()
    }

    /// A typed character.
    pub fn typed(&mut self, c: char) -> Vec<Command> {
        let Some((field, text)) = &mut self.field else {
            return Vec::new();
        };
        if c.is_control() {
            return Vec::new();
        }
        text.push(c);
        let value = text.clone();
        match field {
            Field::Text => vec![Command::SetText(value)],
            Field::Item => vec![Command::SetItem(value)],
            Field::Command => vec![Command::SetText(value)],
        }
    }

    /// A key: backspace edits the field, escape leaves it.
    pub fn key(&mut self, key: &str) -> Vec<Command> {
        let Some((field, text)) = &mut self.field else {
            return Vec::new();
        };
        match key {
            "key.keyboard.backspace" => {
                text.pop();
                let value = text.clone();
                match field {
                    Field::Text => vec![Command::SetText(value)],
                    Field::Item => vec![Command::SetItem(value)],
                    Field::Command => vec![Command::SetText(value)],
                }
            }
            "key.keyboard.enter" | "key.keyboard.escape" => {
                self.field = None;
                Vec::new()
            }
            _ => Vec::new(),
        }
    }

    /// Drags the selected widget: `delta` in surface fractions.
    pub fn drag(&mut self, delta: [f32; 2]) -> Vec<Command> {
        match self.dragging {
            Some(_) => vec![Command::Nudge(delta[0], delta[1])],
            None => Vec::new(),
        }
    }

    pub fn start_drag(&mut self, at: Option<(usize, usize)>) {
        self.dragging = at;
        if at.is_some() {
            self.selection = at;
        }
    }

    pub fn end_drag(&mut self) {
        self.dragging = None;
    }

    /// Draws the screen and collects what the click asked for.
    #[allow(clippy::too_many_arguments)]
    pub fn frame(
        &mut self,
        batch: &mut dyn DrawContext,
        layout: &Layout,
        presets: &[Layout],
        mouse: [f32; 2],
        pressed: bool,
        down: bool,
        measure: &dyn Fn(&str) -> f32,
    ) -> Vec<Command> {
        let mut commands = Vec::new();
        let [width, height] = batch.size();
        if width < 40.0 || height < 40.0 {
            return commands;
        }
        self.card = [width * 0.06, height * 0.06, width * 0.88, height * 0.88];
        let [cx, cy, cw, ch] = self.card;
        batch.fill([0.0, 0.0, width, height], 0xB000_0000);
        batch.fill(self.card, 0xF010_1018);
        batch.fill([cx, cy, cw, 1.0], 0xFF3A_3A4A);
        batch.text("TouchController", [cx + 12.0, cy + 10.0], 0xFFFF_FFFF, true);
        let title = layout.name.clone();
        batch.text(&title, [cx + 12.0, cy + 26.0], 0xFF9A_9AAA, false);

        // Tabs down the left.
        let tab_width = 96.0;
        let mut tab_y = cy + 48.0;
        for tab in Tab::ALL {
            let rect = [cx + 8.0, tab_y, tab_width, 22.0];
            let on = self.tab == tab;
            if button(batch, rect, tab.label(), on, mouse, pressed, measure) {
                self.tab = tab;
                self.message.clear();
            }
            tab_y += 25.0;
        }

        // Done, bottom left.
        if button(
            batch,
            [cx + 8.0, cy + ch - 30.0, tab_width, 22.0],
            "Done",
            false,
            mouse,
            pressed,
            measure,
        ) {
            commands.push(Command::Close);
        }

        let area = [
            cx + tab_width + 20.0,
            cy + 44.0,
            cw - tab_width - 32.0,
            ch - 60.0,
        ];
        let mut ui = Ui {
            batch,
            mouse,
            pressed,
            down,
            measure,
            area,
            y: area[1],
        };
        match self.tab {
            Tab::General => self.general(&mut ui, layout, &mut commands),
            Tab::Layout => self.layout_tab(&mut ui, layout, &mut commands),
            Tab::Presets => self.presets_tab(&mut ui, presets, layout, &mut commands),
            Tab::Layers => self.layers_tab(&mut ui, layout, &mut commands),
            Tab::About => self.about(&mut ui),
        }
        if !self.message.is_empty() {
            batch.text(&self.message, [area[0], cy + ch - 26.0], 0xFFFF_D070, false);
        }
        commands
    }

    fn general(&mut self, ui: &mut Ui<'_>, layout: &Layout, commands: &mut Vec<Command>) {
        let options = &layout.options;
        ui.heading("Controls");
        let (clicked, _) = (
            ui.button_sized(
                "Move method",
                ui.area[2] * 0.55,
                match options.move_method {
                    MoveMethod::Joystick => "Joystick",
                    MoveMethod::Dpad => "D-Pad",
                },
            ),
            (),
        );
        if clicked {
            commands.push(Command::SetMoveMethod(match options.move_method {
                MoveMethod::Joystick => MoveMethod::Dpad,
                MoveMethod::Dpad => MoveMethod::Joystick,
            }));
        }
        let (clicked, _) = (
            ui.button_sized(
                "Control style",
                ui.area[2] * 0.55,
                match options.control_style {
                    ControlStyle::Crosshair => "Crosshair aiming",
                    ControlStyle::Click => "Tap to interact",
                },
            ),
            (),
        );
        if clicked {
            commands.push(Command::SetControlStyle(match options.control_style {
                ControlStyle::Crosshair => ControlStyle::Click,
                ControlStyle::Click => ControlStyle::Crosshair,
            }));
        }
        let (clicked, _) = (
            ui.button_sized(
                "Sprint button",
                ui.area[2] * 0.55,
                match options.sprint_button {
                    SprintPlacement::None => "None",
                    SprintPlacement::Right => "Right",
                    SprintPlacement::RightTop => "Right, top edge",
                },
            ),
            (),
        );
        if clicked {
            commands.push(Command::SetSprintPlacement(match options.sprint_button {
                SprintPlacement::None => SprintPlacement::Right,
                SprintPlacement::Right => SprintPlacement::RightTop,
                SprintPlacement::RightTop => SprintPlacement::None,
            }));
        }
        let (clicked, _) = (
            ui.button_sized(
                "Texture set",
                ui.area[2] * 0.55,
                match options.texture_set {
                    TextureSet::Classic => "Classic",
                    TextureSet::New => "New",
                    TextureSet::ClassicExtended => "Classic extended",
                    TextureSet::NewRegression => "New regression",
                },
            ),
            (),
        );
        if clicked {
            let index = TextureSet::ALL
                .iter()
                .position(|set| *set == options.texture_set)
                .unwrap_or(0);
            commands.push(Command::SetTextureSet(
                TextureSet::ALL[(index + 1) % TextureSet::ALL.len()],
            ));
        }
        let (clicked, _) = (
            ui.button_sized(
                "Left-handed",
                ui.area[2] * 0.55,
                if options.left_handed { "On" } else { "Off" },
            ),
            (),
        );
        if clicked {
            commands.push(Command::SetLeftHanded(!options.left_handed));
        }

        ui.gap();
        ui.heading("Sizes");
        if let Some(value) = ui.slider("Size", options.scale, 0.6, 1.6) {
            commands.push(Command::SetScale(value));
        }
        if let Some(value) = ui.slider("Opacity", options.opacity, 0.2, 1.0) {
            commands.push(Command::SetOpacity(value));
        }
        if let Some(value) = ui.slider("Dead zone", options.deadzone, 0.0, 0.45) {
            commands.push(Command::SetDeadzone(value));
        }

        ui.gap();
        ui.heading("Timing");
        if let Some(value) = ui.slider(
            "Hold-detect time",
            f32::from(options.hold_detect_ticks as u16),
            0.0,
            20.0,
        ) {
            commands.push(Command::SetHoldTicks(value.round() as i32));
        }
        if let Some(value) = ui.slider(
            "Hold-detect distance",
            options.hold_detect_threshold,
            0.0,
            0.10,
        ) {
            commands.push(Command::SetHoldThreshold(value));
        }
        if let Some(value) = ui.slider(
            "Creative break hold",
            f32::from(options.creative_break_hold_ticks as u16),
            0.0,
            40.0,
        ) {
            commands.push(Command::SetCreativeTicks(value.round() as i32));
        }
        if let Some(value) = ui.slider(
            "Double-click time",
            f32::from(options.double_click_ms as u16),
            80.0,
            600.0,
        ) {
            commands.push(Command::SetDoubleMs(value.round() as i32));
        }
    }

    fn layout_tab(&mut self, ui: &mut Ui<'_>, layout: &Layout, commands: &mut Vec<Command>) {
        let layer = layout.layers.get(self.layer.min(layout.layers.len().saturating_sub(1)));
        let widgets: &[Widget] = layer.map_or(&[], |layer| layer.widgets.as_slice());
        ui.heading(&format!(
            "Widgets in {} ({}), drag on the world to move",
            layer.map_or("-", |layer| layer.name.as_str()),
            widgets.len()
        ));
        let per_page = 6;
        let pages = widgets.len().div_ceil(per_page).max(1);
        self.widget_page = self.widget_page.min(pages - 1);
        let start = self.widget_page * per_page;
        for index in start..(start + per_page).min(widgets.len()) {
            let widget = &widgets[index];
            let at = (self.layer, index);
            let label = widget_label(widget);
            let active = self.selection == Some(at);
            if ui.button(&label, active) {
                self.selection = Some(at);
                commands.push(Command::Select(Some(at)));
            }
        }
        row_of_pages(ui, self.widget_page, pages, &mut |page| self.widget_page = page);

        // Add a widget.
        ui.gap();
        let mut kind_y = 0;
        for kind in [
            Kind::Attack,
            Kind::Use,
            Kind::Jump,
            Kind::Sneak,
            Kind::Custom,
            Kind::Dpad,
            Kind::Joystick,
            Kind::Pause,
            Kind::Chat,
        ] {
            if ui.button_sized(&format!("+ {}", kind.id()), ui.area[2] * 0.3, "") {
                commands.push(Command::AddWidget(kind));
            }
            kind_y += 1;
            if kind_y >= 3 {
                break;
            }
        }

        ui.gap();
        if let Some(at) = self.selection
            && at.0 == self.layer
            && let Some(widget) = layout.widget(at)
        {
            ui.heading("Selected");
            ui.label(&format!(
                "{}  action: {}  anchor: {}",
                widget.kind.id(),
                widget.action.id(),
                widget.anchor.id()
            ));
            if ui.button("Next action", false) {
                commands.push(Command::SetAction(1));
            }
            if ui.button("Next anchor", false) {
                commands.push(Command::NextAnchor);
            }
            if ui.button("Snap to anchor", false) {
                commands.push(Command::Snap);
            }
            if ui.button("Texture type", false) {
                commands.push(Command::NextTexture);
            }
            if ui.button("Active look", false) {
                commands.push(Command::NextActive);
            }
            if ui.button(if widget.lock { "Unlock" } else { "Lock" }, widget.lock) {
                commands.push(Command::ToggleLock);
            }
            if ui.button("Text…", self.field.as_ref().is_some_and(|(f, _)| *f == Field::Text)) {
                self.field = Some((Field::Text, widget.text.clone()));
            }
            if ui.button("Item icon…", self.field.as_ref().is_some_and(|(f, _)| *f == Field::Item)) {
                let item = widget.item.clone();
                self.field = Some((Field::Item, item));
            }
            if let Some((field, text)) = &self.field {
                let name = match field {
                    Field::Text => "Text",
                    Field::Item => "Item id",
                    Field::Command => "Command",
                };
                ui.label(&format!("{name}: {text}_"));
            }
            if ui.button("Bigger", false) {
                commands.push(Command::Resize(1.05));
            }
            if ui.button("Smaller", false) {
                commands.push(Command::Resize(0.95));
            }
            if ui.button("More opaque", false) {
                commands.push(Command::SetWidgetOpacity((widget.opacity + 0.1).min(1.0)));
            }
            if ui.button("Less opaque", false) {
                commands.push(Command::SetWidgetOpacity((widget.opacity - 0.1).max(0.1)));
            }
            if ui.button("Duplicate", false) {
                commands.push(Command::DuplicateSelected);
            }
            if ui.button("Delete", false) {
                commands.push(Command::DeleteSelected);
            }
        }
    }

    fn presets_tab(
        &mut self,
        ui: &mut Ui<'_>,
        presets: &[Layout],
        current: &Layout,
        commands: &mut Vec<Command>,
    ) {
        ui.heading("Presets");
        let per_page = 6;
        let pages = presets.len().div_ceil(per_page).max(1);
        self.preset_page = self.preset_page.min(pages - 1);
        let start = self.preset_page * per_page;
        for index in start..(start + per_page).min(presets.len()) {
            let preset = &presets[index];
            let active = preset.name == current.name;
            if ui.button(&preset.name, active) {
                commands.push(Command::SelectPreset(index));
            }
        }
        row_of_pages(ui, self.preset_page, pages, &mut |page| self.preset_page = page);
        ui.gap();
        if ui.button("Save as a copy", false) {
            commands.push(Command::SavePreset);
        }
        if ui.button("Delete this custom preset", false) {
            commands.push(Command::DeletePreset);
        }
        ui.gap();
        ui.label("Built-in presets come back when a custom one is deleted.");
    }

    fn layers_tab(&mut self, ui: &mut Ui<'_>, layout: &Layout, commands: &mut Vec<Command>) {
        ui.heading("Layers");
        let per_page = 5;
        let pages = layout.layers.len().div_ceil(per_page).max(1);
        self.layer_page = self.layer_page.min(pages - 1);
        let start = self.layer_page * per_page;
        for index in start..(start + per_page).min(layout.layers.len()) {
            let layer = &layout.layers[index];
            let label = format!("{} — {}", layer.name, condition_label(&layer.condition));
            let active = self.layer == index;
            if ui.button(&label, active) {
                self.layer = index;
                self.selection = None;
                commands.push(Command::SelectLayer(index));
            }
        }
        row_of_pages(ui, self.layer_page, pages, &mut |page| self.layer_page = page);
        ui.gap();
        if let Some(layer) = layout.layers.get(self.layer) {
            ui.label(&format!("Condition: {}", condition_label(&layer.condition)));
        }
        if ui.button("Next condition", false) {
            commands.push(Command::NextLayerCondition);
        }
        if ui.button("New layer", false) {
            commands.push(Command::AddLayer);
        }
        if ui.button("Delete this layer", false) {
            commands.push(Command::DeleteLayer);
        }
        ui.gap();
        ui.label("A layer shows while its condition holds: on the ground, flying, holding an item…");
    }

    fn about(&mut self, ui: &mut Ui<'_>) {
        ui.heading("TouchController for Horizon");
        ui.label("Bedrock-style touch controls, ported from the TouchController mod.");
        ui.label("Licence: LGPL-3.0-or-later, as the original.");
        ui.label("https://github.com/TouchController/TouchController");
        ui.gap();
        ui.label("The pause button opens this screen; the game's own pause menu is unchanged.");
        ui.label("Screenshot, panorama, the player list and the JEI/REI item lists need things");
        ui.label("the mod API does not expose, so they are not here.");
    }
}

fn widget_label(widget: &Widget) -> String {
    let name = if widget.name.is_empty() {
        widget.kind.id().to_owned()
    } else {
        widget.name.clone()
    };
    format!("{name}  ({})", widget.action.id())
}

fn condition_label(condition: &Condition) -> String {
    match condition {
        Condition::All(items) => format!(
            "all of {}",
            items.iter().map(condition_label).collect::<Vec<_>>().join(", ")
        ),
        Condition::Any(items) => format!(
            "any of {}",
            items.iter().map(condition_label).collect::<Vec<_>>().join(", ")
        ),
        Condition::Not(inner) => format!("not {}", condition_label(inner)),
        other => other.id().replace('_', " "),
    }
}

/// Paging arrows under a list.
fn row_of_pages(ui: &mut Ui<'_>, page: usize, pages: usize, set: &mut dyn FnMut(usize)) {
    if pages <= 1 {
        return;
    }
    let width = ui.area[2] * 0.18;
    if ui.button_sized("<", width, "") && page > 0 {
        set(page - 1);
    }
    ui.label(&format!("{}/{}", page + 1, pages));
    if ui.button_sized(">", width, "") && page + 1 < pages {
        set(page + 1);
    }
}

/// A row-by-row writer over the content area.
struct Ui<'a> {
    batch: &'a mut dyn DrawContext,
    mouse: [f32; 2],
    pressed: bool,
    down: bool,
    measure: &'a dyn Fn(&str) -> f32,
    area: [f32; 4],
    y: f32,
}

impl Ui<'_> {
    fn heading(&mut self, text: &str) {
        self.batch
            .text(text, [self.area[0], self.y], 0xFFFF_E080, true);
        self.y += 22.0;
    }

    fn label(&mut self, text: &str) {
        self.batch
            .text(text, [self.area[0], self.y], 0xFFC0_C0D0, false);
        self.y += 18.0;
    }

    fn gap(&mut self) {
        self.y += 8.0;
    }

    fn inside(&self, rect: [f32; 4]) -> bool {
        self.mouse[0] >= rect[0]
            && self.mouse[0] <= rect[0] + rect[2]
            && self.mouse[1] >= rect[1]
            && self.mouse[1] <= rect[1] + rect[3]
    }

    /// A full-width row button.
    fn button(&mut self, text: &str, active: bool) -> bool {
        let width = self.area[2] * 0.55;
        let rect = [self.area[0], self.y, width, 20.0];
        let clicked = button(
            self.batch,
            rect,
            text,
            active,
            self.mouse,
            self.pressed,
            self.measure,
        );
        self.y += 23.0;
        clicked
    }

    fn button_sized(&mut self, text: &str, width: f32, right: &str) -> bool {
        let rect = [self.area[0], self.y, width, 20.0];
        let clicked = button(
            self.batch,
            rect,
            text,
            false,
            self.mouse,
            self.pressed,
            self.measure,
        );
        if !right.is_empty() {
            self.batch
                .text(right, [self.area[0] + width + 8.0, self.y + 6.0], 0xFF9A_9AAA, false);
        }
        self.y += 23.0;
        clicked
    }

    /// A slider row: returns the value while it is dragged.
    fn slider(&mut self, text: &str, value: f32, min: f32, max: f32) -> Option<f32> {
        let width = self.area[2] * 0.55;
        let rect = [self.area[0], self.y + 14.0, width, 8.0];
        self.batch
            .text(text, [self.area[0], self.y], 0xFFC0_C0D0, false);
        let shaft = [rect[0], rect[1], rect[2], rect[3]];
        self.batch.fill(shaft, 0xFF2A_2A38);
        let fraction = ((value - min) / (max - min).max(0.0001)).clamp(0.0, 1.0);
        self.batch
            .fill([shaft[0], shaft[1], shaft[2] * fraction, shaft[3]], 0xFF4A_C08A);
        let knob = [shaft[0] + shaft[2] * fraction - 3.0, shaft[1] - 3.0, 6.0, 14.0];
        self.batch.fill(knob, 0xFFE0_E0F0);
        self.y += 34.0;
        if self.down && self.inside([shaft[0], shaft[1] - 8.0, shaft[2], shaft[3] + 16.0]) {
            let t = ((self.mouse[0] - shaft[0]) / shaft[2].max(1.0)).clamp(0.0, 1.0);
            return Some(min + t * (max - min));
        }
        None
    }
}

/// A clickable row: `active` draws it lit.
fn button(
    batch: &mut dyn DrawContext,
    rect: [f32; 4],
    text: &str,
    active: bool,
    mouse: [f32; 2],
    pressed: bool,
    measure: &dyn Fn(&str) -> f32,
) -> bool {
    let hovered = mouse[0] >= rect[0]
        && mouse[0] <= rect[0] + rect[2]
        && mouse[1] >= rect[1]
        && mouse[1] <= rect[1] + rect[3];
    let background = if active {
        0xFF37_5A48
    } else if hovered {
        0xFF26_2634
    } else {
        0xFF1C_1C26
    };
    batch.fill(rect, background);
    batch.fill([rect[0], rect[1], rect[2], 1.0], 0xFF3A_3A4A);
    let _ = measure;
    batch.text(
        text,
        [rect[0] + 6.0, rect[1] + (rect[3] - 8.0) / 2.0],
        0xFFF0_F0F8,
        false,
    );
    pressed && hovered
}

/// Whether a texture style is a fill, for the editor's label.
pub fn texture_label(texture: &Texture) -> &'static str {
    match texture {
        Texture::Empty => "empty",
        Texture::Fill { .. } => "fill",
        Texture::Sprite => "sprite",
    }
}

/// The action list's label for an action.
pub fn action_label(action: &Action) -> &'static str {
    Action::CHOICES
        .iter()
        .find(|(id, _)| *id == action.id())
        .map_or("Nothing", |(_, label)| label)
}

/// The next action in the editor's list, wrapping round.
pub fn next_action(action: &Action) -> Action {
    let current = Action::CHOICES
        .iter()
        .position(|(id, _)| *id == action.id())
        .unwrap_or(0);
    let (id, _) = Action::CHOICES[(current + 1) % Action::CHOICES.len()];
    Action::from_id(id).unwrap_or(Action::None)
}

/// The active-look names, for the editor.
pub fn active_label(active: ActiveTexture) -> &'static str {
    match active {
        ActiveTexture::Switch => "switch",
        ActiveTexture::Gray => "gray",
        ActiveTexture::Same => "same",
    }
}

/// The next active look.
pub fn next_active(active: ActiveTexture) -> ActiveTexture {
    match active {
        ActiveTexture::Switch => ActiveTexture::Gray,
        ActiveTexture::Gray => ActiveTexture::Same,
        ActiveTexture::Same => ActiveTexture::Switch,
    }
}

/// The next texture style, keeping a fill's colours.
pub fn next_texture(texture: &Texture) -> Texture {
    match texture {
        Texture::Empty => Texture::Fill {
            background: 0x6600_0000,
            border: 0x99FF_FFFF,
            border_width: 1.0,
        },
        Texture::Fill { .. } => Texture::Sprite,
        Texture::Sprite => Texture::Empty,
    }
}

/// The next anchor.
pub fn next_anchor(anchor: Anchor) -> Anchor {
    let index = Anchor::ALL
        .iter()
        .position(|candidate| *candidate == anchor)
        .unwrap_or(0);
    Anchor::ALL[(index + 1) % Anchor::ALL.len()]
}

/// The next layer condition in the editor's cycle.
pub fn next_condition(condition: &Condition) -> Condition {
    const CYCLE: [Condition; 8] = [
        Condition::Always,
        Condition::OnGround,
        Condition::NotOnGround,
        Condition::Flying,
        Condition::CanFly,
        Condition::HoldingItem,
        Condition::BlockSelected,
        Condition::EntitySelected,
    ];
    let index = CYCLE
        .iter()
        .position(|candidate| candidate == condition)
        .unwrap_or(0);
    CYCLE[(index + 1) % CYCLE.len()].clone()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_action_cycle_visits_every_choice_and_comes_back() {
        let mut action = Action::None;
        let mut seen = std::collections::HashSet::new();
        for _ in 0..Action::CHOICES.len() {
            seen.insert(action.id());
            action = next_action(&action);
        }
        assert_eq!(action, Action::None);
        assert!(seen.len() > 15, "{seen:?}");
    }

    #[test]
    fn the_condition_cycle_visits_every_builtin() {
        let mut condition = Condition::Always;
        for _ in 0..8 {
            condition = next_condition(&condition);
        }
        assert_eq!(condition, Condition::Always);
    }

    #[test]
    fn a_typing_field_edits_the_widget_text() {
        let mut screen = Screen::default();
        screen.field = Some((Field::Text, String::new()));
        assert_eq!(screen.typed('A'), vec![Command::SetText("A".to_owned())]);
        screen.typed('b');
        assert_eq!(
            screen.key("key.keyboard.backspace"),
            vec![Command::SetText("A".to_owned())]
        );
        assert!(screen.key("key.keyboard.escape").is_empty());
        assert!(!screen.typing());
    }
}
