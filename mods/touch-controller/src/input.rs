//! Driving a preset with fingers: which widget a finger takes, what its press
//! does, and the gestures beyond a press (double click, swipe, grab, hold).
//!
//! Nothing here talks to the game. A finger produces [`Effect`]s, and the mod
//! runs them through the host, so the whole state machine is testable without a
//! game and the host calls stay in one place.
use crate::model::{Action, Gesture, Kind, Layout};

/// What a finger asks the game to do.
#[derive(Clone, Debug, PartialEq)]
pub enum Effect {
    /// Hold or let go of a vanilla mapping.
    Hold(&'static str, bool),
    /// Click a vanilla mapping once.
    Click(&'static str),
    Chat,
    Menu,
    HideHud,
    Perspective,
    Inventory,
    SwapHands,
    Drop,
    Command(String),
    Disconnect,
}

impl Effect {
    /// The effects `action` has when a finger presses it (`down`) or lets it go.
    pub fn of(action: &Action, down: bool) -> Vec<Self> {
        match action {
            Action::Hold(mapping) => {
                if down {
                    // A click starts it at once; the held mapping carries it on.
                    vec![Self::Click(mapping), Self::Hold(mapping, true)]
                } else {
                    vec![Self::Hold(mapping, false)]
                }
            }
            Action::Click(mapping) => {
                if down {
                    vec![Self::Click(mapping)]
                } else {
                    Vec::new()
                }
            }
            Action::Chat => once(down, Self::Chat),
            Action::Menu => once(down, Self::Menu),
            Action::HideHud => once(down, Self::HideHud),
            Action::Perspective => once(down, Self::Perspective),
            Action::Inventory => once(down, Self::Inventory),
            Action::SwapHands => once(down, Self::SwapHands),
            Action::Drop => once(down, Self::Drop),
            Action::Command(command) => {
                once(down, Self::Command(command.clone()))
            }
            Action::Disconnect => once(down, Self::Disconnect),
            Action::None => Vec::new(),
        }
    }
}

fn once(down: bool, effect: Effect) -> Vec<Effect> {
    if down { vec![effect] } else { Vec::new() }
}

/// A touch's stage, as `touch_input` reports it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phase {
    Down,
    Move,
    Up,
    Cancel,
}

impl Phase {
    pub fn from_i32(phase: i32) -> Self {
        match phase {
            0 => Self::Down,
            1 => Self::Move,
            3 => Self::Cancel,
            _ => Self::Up,
        }
    }
}

/// One finger the mod owns.
#[derive(Clone, Debug)]
struct Finger {
    id: u64,
    /// The button it presses, if any.
    target: Option<(usize, usize)>,
    /// The stick it moves, if any.
    stick: Option<(usize, usize)>,
    origin: [f32; 2],
    started_ms: u64,
    moved: bool,
    /// A swipe already fired for this finger.
    swiped: bool,
    /// A grab already fired for this finger.
    grabbed: bool,
    /// A hold already fired for this finger.
    held: bool,
    /// Whether the base hold (mining/use) has been sent for an attack or use button.
    base_hold: bool,
    /// The mapping a locking swipe holds until the finger lifts.
    locking: Option<&'static str>,
    /// Whether this press fired a double-click trigger instead of its action.
    doubled: bool,
}

/// The fingers and what they are doing.
#[derive(Default)]
pub struct Runtime {
    fingers: Vec<Finger>,
    /// The stick's movement: forward, strafe.
    stick: [f32; 2],
    stick_target: Option<(usize, usize)>,
    /// The widget each finger holds, for drawing its active state.
    held: Vec<(usize, usize)>,
    /// The last press that could start a double click.
    last_press: Option<((usize, usize), u64)>,
    /// The D-pad's extra button is down.
    extra: bool,
}

impl Runtime {
    pub fn held(&self) -> &[(usize, usize)] {
        &self.held
    }

    pub fn stick(&self) -> [f32; 2] {
        self.stick
    }

    pub fn stick_target(&self) -> Option<(usize, usize)> {
        self.stick_target
    }

    #[allow(dead_code)]
    pub fn is_held(&self, at: (usize, usize)) -> bool {
        self.held.contains(&at)
    }

    #[allow(dead_code)]
    pub fn extra_held(&self) -> bool {
        self.extra
    }

    #[allow(dead_code)]
    pub fn fingers(&self) -> usize {
        self.fingers.len()
    }

    /// One touch: whether the mod takes the finger, and what it does.
    #[allow(clippy::too_many_arguments)]
    pub fn touch(
        &mut self,
        layout: &Layout,
        visible: &[(usize, usize)],
        id: u64,
        phase: Phase,
        point: [f32; 2],
        aspect: f32,
        now_ms: u64,
    ) -> (bool, Vec<Effect>) {
        let deadzone = layout.options.deadzone;
        match phase {
            Phase::Down => self.down(layout, visible, id, point, aspect, now_ms, deadzone),
            Phase::Move => self.move_(layout, id, point, aspect, now_ms),
            Phase::Up | Phase::Cancel => self.up(layout, id),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn down(
        &mut self,
        layout: &Layout,
        visible: &[(usize, usize)],
        id: u64,
        point: [f32; 2],
        aspect: f32,
        now_ms: u64,
        deadzone: f32,
    ) -> (bool, Vec<Effect>) {
        let hit = visible.iter().copied().rev().find(|at| {
            layout
                .widget(*at)
                .is_some_and(|widget| widget.contains(point, aspect))
        });
        let Some(at) = hit else {
            return (false, Vec::new());
        };
        let Some(widget) = layout.widget(at) else {
            return (false, Vec::new());
        };
        if widget.kind.is_stick() {
            self.fingers.push(Finger {
                id,
                target: None,
                stick: Some(at),
                origin: point,
                started_ms: now_ms,
                moved: false,
                swiped: false,
                grabbed: false,
                held: false,
                base_hold: false,
                locking: None,
                doubled: false,
            });
            self.stick_target = Some(at);
            self.stick = match widget.kind {
                Kind::Dpad => widget.dpad_vector(point, aspect, deadzone),
                _ => widget.stick_vector(point, aspect, deadzone),
            };
            return (true, Vec::new());
        }

        let mut effects = Vec::new();
        let double = widget
            .triggers
            .iter()
            .find(|trigger| trigger.gesture == Gesture::DoubleClick);
        let repeated = self
            .last_press
            .is_some_and(|(last, at_ms)| {
                last == at && now_ms.saturating_sub(at_ms) <= u64::from(widget_double_ms(layout))
            });
        self.last_press = Some((at, now_ms));
        self.fingers.push(Finger {
            id,
            target: Some(at),
            stick: None,
            origin: point,
            started_ms: now_ms,
            moved: false,
            swiped: false,
            grabbed: false,
            held: false,
            base_hold: false,
            locking: None,
            doubled: repeated && double.is_some(),
        });
        self.held.push(at);
        if repeated && let Some(trigger) = double {
            effects.extend(Effect::of(&trigger.action, true));
        } else if is_delayed_hold(&widget.action) {
            // Attack/use: a tap only attacks/uses; holding starts mining/using
            // after the hold-detect time, handled in tick().
        } else {
            effects.extend(Effect::of(&widget.action, true));
        }
        (true, effects)
    }

    fn move_(
        &mut self,
        layout: &Layout,
        id: u64,
        point: [f32; 2],
        aspect: f32,
        now_ms: u64,
    ) -> (bool, Vec<Effect>) {
        let Some(index) = self.fingers.iter().position(|finger| finger.id == id) else {
            return (false, Vec::new());
        };
        let finger = self.fingers[index].clone();
        let deadzone = layout.options.deadzone;
        let mut effects = Vec::new();
        if let Some(at) = finger.stick {
            if let Some(widget) = layout.widget(at) {
                let vector = match widget.kind {
                    Kind::Dpad => widget.dpad_vector(point, aspect, deadzone),
                    _ => widget.stick_vector(point, aspect, deadzone),
                };
                self.stick = vector;
                self.stick_target = Some(at);
            }
            return (true, effects);
        }
        let Some(at) = finger.target else {
            return (false, Vec::new());
        };
        let Some(widget) = layout.widget(at) else {
            return (true, effects);
        };
        let aspect = aspect.max(0.1);
        let dx = (point[0] - finger.origin[0]) * aspect;
        let dy = point[1] - finger.origin[1];
        let distance = (dx * dx + dy * dy).sqrt();
        let moved = distance > layout.options.hold_detect_threshold.max(0.008);
        if moved && !finger.moved {
            if let Some(finger) = self.fingers.get_mut(index) {
                finger.moved = true;
            }
        }
        // A swipe fires once per finger; a locking one stays held until the lift.
        if moved && !finger.swiped {
            for trigger in &widget.triggers {
                let Gesture::Swipe { dx: bx, dy: by, locking } = trigger.gesture else {
                    continue;
                };
                let Some(direction) = swipe_direction(dx, dy) else {
                    continue;
                };
                if direction == (bx, by) {
                    effects.extend(Effect::of(&trigger.action, true));
                    if let Action::Hold(mapping) = trigger.action {
                        if locking {
                            if let Some(finger) = self.fingers.get_mut(index) {
                                finger.locking = Some(mapping);
                            }
                        } else {
                            effects.push(Effect::Hold(mapping, false));
                        }
                    }
                    if let Some(finger) = self.fingers.get_mut(index) {
                        finger.swiped = true;
                    }
                    break;
                }
            }
        }
        if moved && !finger.grabbed {
            if let Some(trigger) = widget
                .triggers
                .iter()
                .find(|trigger| trigger.gesture == Gesture::Grab)
            {
                effects.extend(Effect::of(&trigger.action, true));
                if let Some(finger) = self.fingers.get_mut(index) {
                    finger.grabbed = true;
                }
            }
        }
        let _ = now_ms;
        (true, effects)
    }

    /// The buttons and sticks whose hold time has run out: a hold trigger fires
    /// once, when a still finger has been down long enough.
    pub fn tick(&mut self, layout: &Layout, now_ms: u64) -> Vec<Effect> {
        let mut effects = Vec::new();
        let hold_ms = u64::from(layout.options.hold_detect_ticks) * 50;
        for finger in &mut self.fingers {
            if finger.held || finger.moved {
                continue;
            }
            let Some(at) = finger.target else {
                continue;
            };
            let Some(widget) = layout.widget(at) else {
                continue;
            };
            let mut fired = false;
            if let Some(trigger) = widget
                .triggers
                .iter()
                .find(|trigger| trigger.gesture == Gesture::Hold)
                && now_ms.saturating_sub(finger.started_ms) >= hold_ms
            {
                effects.extend(Effect::of(&trigger.action, true));
                finger.held = true;
                fired = true;
            }
            // Attack/use buttons: hold long enough to start mining/using.
            if !fired
                && !finger.base_hold
                && is_delayed_hold(&widget.action)
                && now_ms.saturating_sub(finger.started_ms) >= hold_ms
            {
                if let Action::Hold(mapping) = &widget.action {
                    effects.push(Effect::Hold(mapping, true));
                    finger.base_hold = true;
                }
            }
        }
        effects
    }

    fn up(&mut self, layout: &Layout, id: u64) -> (bool, Vec<Effect>) {
        let Some(index) = self.fingers.iter().position(|finger| finger.id == id) else {
            return (false, Vec::new());
        };
        let finger = self.fingers.remove(index);
        let mut effects = Vec::new();
        if let Some(mapping) = finger.locking {
            effects.push(Effect::Hold(mapping, false));
        }
        if let Some(at) = finger.target
            && let Some(widget) = layout.widget(at)
        {
            match &widget.action {
                Action::Hold(mapping)
                    if *mapping == "key.attack" || *mapping == "key.use" =>
                {
                    if finger.base_hold {
                        effects.push(Effect::Hold(mapping, false));
                    } else if !finger.moved {
                        effects.push(Effect::Click(mapping));
                    }
                }
                _ => effects.extend(Effect::of(&widget.action, false)),
            }
            if finger.doubled
                && let Some(trigger) = widget
                    .triggers
                    .iter()
                    .find(|trigger| trigger.gesture == Gesture::DoubleClick)
            {
                effects.extend(Effect::of(&trigger.action, false));
            }
        }
        if let Some(at) = finger.stick {
            if self.fingers.iter().all(|other| other.stick != Some(at)) {
                self.stick = [0.0, 0.0];
                self.stick_target = None;
            }
        }
        if let Some(at) = finger.target {
            if self.fingers.iter().all(|other| other.target != Some(at)) {
                self.held.retain(|held| *held != at);
            }
        }
        (true, effects)
    }

    /// Lets go of everything: a world that closes under the fingers.
    pub fn release_all(&mut self, layout: &Layout) -> Vec<Effect> {
        let mut effects = Vec::new();
        for finger in &self.fingers {
            if let Some(at) = finger.target
                && let Some(widget) = layout.widget(at)
            {
                match &widget.action {
                    Action::Hold(mapping)
                        if (*mapping == "key.attack" || *mapping == "key.use") && finger.base_hold =>
                    {
                        effects.push(Effect::Hold(mapping, false));
                    }
                    Action::Hold(_) => effects.extend(Effect::of(&widget.action, false)),
                    _ => effects.extend(Effect::of(&widget.action, false)),
                }
            }
            if let Some(mapping) = finger.locking {
                effects.push(Effect::Hold(mapping, false));
            }
        }
        self.fingers.clear();
        self.held.clear();
        self.stick = [0.0, 0.0];
        self.stick_target = None;
        self.extra = false;
        effects
    }

    /// The movement the stick asks for, if a finger holds it.
    pub fn movement(&self) -> Option<[f32; 2]> {
        self.stick_target.map(|_| self.stick)
    }
}

fn widget_double_ms(layout: &Layout) -> u32 {
    layout.options.double_click_ms
}

/// Attack/use buttons hold to mine/use; a tap only clicks.
fn is_delayed_hold(action: &Action) -> bool {
    matches!(action, Action::Hold(mapping) if *mapping == "key.attack" || *mapping == "key.use")
}

/// The unit direction of a slide, when it is clearly one way.
fn swipe_direction(dx: f32, dy: f32) -> Option<(i8, i8)> {
    let length = (dx * dx + dy * dy).sqrt();
    if length < 0.03 {
        return None;
    }
    let x = dx / length;
    let y = dy / length;
    if x.abs() > 0.7 {
        Some((x.signum() as i8, 0))
    } else if y.abs() > 0.7 {
        Some((0, y.signum() as i8))
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{Kind, Widget};

    const ASPECT: f32 = 2.16;

    fn layout_with(widgets: Vec<Widget>) -> Layout {
        let mut layout = Layout::default_preset();
        layout.layers.truncate(1);
        layout.layers[0].widgets = widgets;
        layout
    }

    fn all(layout: &Layout) -> Vec<(usize, usize)> {
        layout.visible(|_| true)
    }

    #[test]
    fn a_press_on_a_button_holds_its_mapping_until_the_lift() {
        let attack = Widget::new(Kind::Attack);
        let layout = layout_with(vec![attack.clone()]);
        let mut runtime = Runtime::default();
        let (claimed, effects) = runtime.touch(
            &layout,
            &all(&layout),
            1,
            Phase::Down,
            [attack.cx, attack.cy],
            ASPECT,
            0,
        );
        assert!(claimed);
        assert!(effects.is_empty());
        assert!(runtime.is_held((0, 0)));
        let (_, up_effects) = runtime.touch(
            &layout,
            &all(&layout),
            1,
            Phase::Up,
            [attack.cx, attack.cy],
            ASPECT,
            10,
        );
        assert_eq!(up_effects, vec![Effect::Click("key.attack")]);
        assert!(!runtime.is_held((0, 0)));
    }

    #[test]
    fn a_press_between_buttons_is_the_games_own() {
        let attack = Widget::new(Kind::Attack);
        let layout = layout_with(vec![attack]);
        let mut runtime = Runtime::default();
        let (claimed, effects) = runtime.touch(
            &layout,
            &all(&layout),
            1,
            Phase::Down,
            [0.5, 0.2],
            ASPECT,
            0,
        );
        assert!(!claimed);
        assert!(effects.is_empty());
    }

    #[test]
    fn the_stick_moves_and_lets_go() {
        let stick = Widget::new(Kind::Joystick);
        let layout = layout_with(vec![stick.clone()]);
        let mut runtime = Runtime::default();
        let radius = stick.size / 2.0;
        runtime.touch(
            &layout,
            &all(&layout),
            7,
            Phase::Down,
            [stick.cx, stick.cy],
            ASPECT,
            0,
        );
        runtime.touch(
            &layout,
            &all(&layout),
            7,
            Phase::Move,
            [stick.cx, stick.cy - radius],
            ASPECT,
            10,
        );
        let [forward, _] = runtime.movement().unwrap();
        assert!(forward > 0.8);
        runtime.touch(
            &layout,
            &all(&layout),
            7,
            Phase::Up,
            [stick.cx, stick.cy - radius],
            ASPECT,
            20,
        );
        assert!(runtime.movement().is_none());
    }

    #[test]
    fn a_swipe_fires_a_trigger_once() {
        let mut attack = Widget::new(Kind::Attack);
        attack.triggers.push(crate::model::Trigger {
            gesture: Gesture::Swipe {
                dx: -1,
                dy: 0,
                locking: false,
            },
            action: Action::Click("key.drop"),
            interval_ms: 300,
        });
        let layout = layout_with(vec![attack.clone()]);
        let mut runtime = Runtime::default();
        runtime.touch(
            &layout,
            &all(&layout),
            3,
            Phase::Down,
            [attack.cx, attack.cy],
            ASPECT,
            0,
        );
        let (_, effects) = runtime.touch(
            &layout,
            &all(&layout),
            3,
            Phase::Move,
            [attack.cx - 0.15, attack.cy],
            ASPECT,
            50,
        );
        assert!(effects.contains(&Effect::Click("key.drop")), "{effects:?}");
        let (_, again) = runtime.touch(
            &layout,
            &all(&layout),
            3,
            Phase::Move,
            [attack.cx - 0.25, attack.cy],
            ASPECT,
            60,
        );
        assert!(again.is_empty(), "a swipe fires once: {again:?}");
    }

    #[test]
    fn a_double_click_fires_its_trigger_instead_of_the_action() {
        let mut attack = Widget::new(Kind::Attack);
        attack.triggers.push(crate::model::Trigger {
            gesture: Gesture::DoubleClick,
            action: Action::Click("key.pickItem"),
            interval_ms: 300,
        });
        let layout = layout_with(vec![attack.clone()]);
        let mut runtime = Runtime::default();
        runtime.touch(&layout, &all(&layout), 1, Phase::Down, [attack.cx, attack.cy], ASPECT, 0);
        runtime.touch(&layout, &all(&layout), 1, Phase::Up, [attack.cx, attack.cy], ASPECT, 40);
        let (_, effects) = runtime.touch(
            &layout,
            &all(&layout),
            2,
            Phase::Down,
            [attack.cx, attack.cy],
            ASPECT,
            120,
        );
        assert_eq!(effects, vec![Effect::Click("key.pickItem")]);
    }

    #[test]
    fn a_hold_trigger_fires_after_the_hold_time() {
        let mut attack = Widget::new(Kind::Attack);
        attack.triggers.push(crate::model::Trigger {
            gesture: Gesture::Hold,
            action: Action::Click("key.drop"),
            interval_ms: 300,
        });
        let layout = layout_with(vec![attack.clone()]);
        let mut runtime = Runtime::default();
        runtime.touch(&layout, &all(&layout), 1, Phase::Down, [attack.cx, attack.cy], ASPECT, 0);
        assert!(runtime.tick(&layout, 100).is_empty());
        let effects = runtime.tick(&layout, 900);
        assert_eq!(effects, vec![Effect::Click("key.drop")]);
        assert!(runtime.tick(&layout, 1000).is_empty());
    }

    #[test]
    fn a_layer_that_is_not_shown_is_not_hit() {
        let attack = Widget::new(Kind::Attack);
        let layout = layout_with(vec![attack.clone()]);
        let mut runtime = Runtime::default();
        let (claimed, _) = runtime.touch(
            &layout,
            &[],
            1,
            Phase::Down,
            [attack.cx, attack.cy],
            ASPECT,
            0,
        );
        assert!(!claimed);
    }
}
