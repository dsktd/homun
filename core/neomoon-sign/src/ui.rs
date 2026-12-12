//! The popup itself: a layer-shell surface on the overlay layer, answered with the pointer only.
//! It takes no keyboard focus, so nothing typed elsewhere reaches it and it steals no key.

use std::io;
use std::os::fd::AsRawFd;
use std::time::Instant;

use neomoon_core::ask::Store;
use smithay_client_toolkit::compositor::CompositorHandler;
use smithay_client_toolkit::compositor::CompositorState;
use smithay_client_toolkit::delegate_compositor;
use smithay_client_toolkit::delegate_layer;
use smithay_client_toolkit::delegate_output;
use smithay_client_toolkit::delegate_pointer;
use smithay_client_toolkit::delegate_registry;
use smithay_client_toolkit::delegate_seat;
use smithay_client_toolkit::delegate_shm;
use smithay_client_toolkit::output::OutputHandler;
use smithay_client_toolkit::output::OutputState;
use smithay_client_toolkit::registry::ProvidesRegistryState;
use smithay_client_toolkit::registry::RegistryState;
use smithay_client_toolkit::registry_handlers;
use smithay_client_toolkit::seat::Capability;
use smithay_client_toolkit::seat::SeatHandler;
use smithay_client_toolkit::seat::SeatState;
use smithay_client_toolkit::seat::pointer::PointerEvent;
use smithay_client_toolkit::seat::pointer::PointerEventKind;
use smithay_client_toolkit::seat::pointer::PointerHandler;
use smithay_client_toolkit::shell::WaylandSurface;
use smithay_client_toolkit::shell::wlr_layer::Anchor;
use smithay_client_toolkit::shell::wlr_layer::KeyboardInteractivity;
use smithay_client_toolkit::shell::wlr_layer::Layer;
use smithay_client_toolkit::shell::wlr_layer::LayerShell;
use smithay_client_toolkit::shell::wlr_layer::LayerShellHandler;
use smithay_client_toolkit::shell::wlr_layer::LayerSurface;
use smithay_client_toolkit::shell::wlr_layer::LayerSurfaceConfigure;
use smithay_client_toolkit::shm::Shm;
use smithay_client_toolkit::shm::ShmHandler;
use smithay_client_toolkit::shm::slot::SlotPool;
use wayland_client::Connection;
use wayland_client::QueueHandle;
use wayland_client::globals::registry_queue_init;
use wayland_client::protocol::wl_output;
use wayland_client::protocol::wl_pointer;
use wayland_client::protocol::wl_seat;
use wayland_client::protocol::wl_shm;
use wayland_client::protocol::wl_surface;

use crate::draw::Frame;
use crate::draw::Layout;
use crate::draw::Painter;
use crate::hold::ARM_MS;
use crate::hold::Hold;
use crate::sign::Choice;
use crate::sign::View;

/// The left pointer button (linux/input-event-codes.h BTN_LEFT).
const BTN_LEFT: u32 = 0x110;
/// How often the popup looks at its clock and at the store (milliseconds).
const TICK_MS: i32 = 40;

/// How a popup ended.
#[derive(Debug, PartialEq)]
pub enum Outcome {
    Chose(Choice),
    /// The user put it off: no verdict, the terminal prompt stays.
    Later,
    /// It expired, was answered elsewhere, or the compositor closed it.
    Gone,
}

struct Popup {
    registry: RegistryState,
    seats: SeatState,
    outputs: OutputState,
    shm: Shm,
    pool: SlotPool,
    layer: LayerSurface,
    pointer: Option<wl_pointer::WlPointer>,
    layout: Layout,
    scale: u32,
    configured: bool,
    start: Instant,
    hold: Hold,
    /// The pointer's place on the popup, while it is there.
    at: Option<(f64, f64)>,
    outcome: Option<Outcome>,
    /// What the last paint showed, to paint again only on a change.
    painted: Option<(i64, bool, u32, u32)>,
}

impl Popup {
    fn now(&self) -> u64 {
        self.start.elapsed().as_millis() as u64
    }

    fn armed(&self) -> bool {
        self.now() >= ARM_MS
    }

    fn on_allow(&self) -> bool {
        match (self.layout.allow, self.at) {
            (Some(allow), Some((x, y))) => allow.holds(x, y),
            _ => false,
        }
    }

    fn paint(
        &mut self,
        view: &View,
        painter: &mut Painter,
        left: i64,
    ) {
        if !self.configured {
            return;
        }
        let frame = Frame { left, armed: self.armed(), progress: self.hold.progress(self.now()) };
        let key = (left, frame.armed, (frame.progress * 200.0) as u32, self.scale);
        if self.painted == Some(key) {
            return;
        }
        let (w, h) = (self.layout.w * self.scale, self.layout.h * self.scale);
        let Ok((buffer, canvas)) =
            self.pool.create_buffer(w as i32, h as i32, w as i32 * 4, wl_shm::Format::Argb8888)
        else {
            return;
        };
        painter.paint(canvas, view, &self.layout, &frame, self.scale);
        let surface = self.layer.wl_surface();
        surface.set_buffer_scale(self.scale as i32);
        surface.damage_buffer(0, 0, w as i32, h as i32);
        if buffer.attach_to(surface).is_ok() {
            self.layer.commit();
            self.painted = Some(key);
        }
    }
}

impl CompositorHandler for Popup {
    fn scale_factor_changed(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: &wl_surface::WlSurface,
        factor: i32,
    ) {
        self.scale = factor.clamp(1, 4) as u32;
    }

    fn transform_changed(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: &wl_surface::WlSurface,
        _: wl_output::Transform,
    ) {
    }

    fn frame(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: &wl_surface::WlSurface,
        _: u32,
    ) {
    }

    fn surface_enter(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: &wl_surface::WlSurface,
        _: &wl_output::WlOutput,
    ) {
    }

    fn surface_leave(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: &wl_surface::WlSurface,
        _: &wl_output::WlOutput,
    ) {
    }
}

impl OutputHandler for Popup {
    fn output_state(&mut self) -> &mut OutputState {
        &mut self.outputs
    }

    fn new_output(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: wl_output::WlOutput,
    ) {
    }

    fn update_output(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: wl_output::WlOutput,
    ) {
    }

    fn output_destroyed(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: wl_output::WlOutput,
    ) {
    }
}

impl LayerShellHandler for Popup {
    fn closed(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: &LayerSurface,
    ) {
        self.outcome = Some(Outcome::Gone);
    }

    fn configure(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: &LayerSurface,
        _: LayerSurfaceConfigure,
        _: u32,
    ) {
        if !self.configured {
            // The popup is on screen from here: the arming delay and every hold count from now.
            self.configured = true;
            self.start = Instant::now();
            self.hold = Hold::new(0);
        }
    }
}

impl SeatHandler for Popup {
    fn seat_state(&mut self) -> &mut SeatState {
        &mut self.seats
    }

    fn new_seat(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: wl_seat::WlSeat,
    ) {
    }

    fn new_capability(
        &mut self,
        _: &Connection,
        qh: &QueueHandle<Self>,
        seat: wl_seat::WlSeat,
        capability: Capability,
    ) {
        if capability == Capability::Pointer && self.pointer.is_none() {
            self.pointer = self.seats.get_pointer(qh, &seat).ok();
        }
    }

    fn remove_capability(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: wl_seat::WlSeat,
        capability: Capability,
    ) {
        if capability == Capability::Pointer {
            if let Some(pointer) = self.pointer.take() {
                pointer.release();
            }
            self.at = None;
            self.hold.cancel();
        }
    }

    fn remove_seat(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: wl_seat::WlSeat,
    ) {
    }
}

impl PointerHandler for Popup {
    fn pointer_frame(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: &wl_pointer::WlPointer,
        events: &[PointerEvent],
    ) {
        for event in events {
            if &event.surface != self.layer.wl_surface() {
                continue;
            }
            match event.kind {
                PointerEventKind::Enter { .. } | PointerEventKind::Motion { .. } => {
                    self.at = Some(event.position);
                    if !self.on_allow() {
                        self.hold.cancel();
                    }
                }
                PointerEventKind::Leave { .. } => {
                    self.at = None;
                    self.hold.cancel();
                }
                PointerEventKind::Press { button, .. } => {
                    self.at = Some(event.position);
                    let (x, y) = event.position;
                    let now = self.now();
                    // Any button is a press for the hold: only the left one on Allow starts it,
                    // and any other press ends it.
                    self.hold.press(now, button == BTN_LEFT && self.on_allow());
                    if button == BTN_LEFT && self.armed() && self.outcome.is_none() {
                        if self.layout.deny.holds(x, y) {
                            self.outcome = Some(Outcome::Chose(Choice::Deny));
                        } else if self.layout.later.holds(x, y) {
                            self.outcome = Some(Outcome::Later);
                        }
                    }
                }
                PointerEventKind::Release { .. } => self.hold.cancel(),
                PointerEventKind::Axis { .. } => {}
            }
        }
    }
}

impl ShmHandler for Popup {
    fn shm_state(&mut self) -> &mut Shm {
        &mut self.shm
    }
}

impl ProvidesRegistryState for Popup {
    fn registry(&mut self) -> &mut RegistryState {
        &mut self.registry
    }

    registry_handlers![OutputState, SeatState];
}

delegate_compositor!(Popup);
delegate_output!(Popup);
delegate_shm!(Popup);
delegate_seat!(Popup);
delegate_pointer!(Popup);
delegate_layer!(Popup);
delegate_registry!(Popup);

/// Shows `view` until the user chooses, puts it off, or the ask is gone (expired by `clock`, or
/// answered in `store` by someone else). A hold that completes is `Outcome::Chose(Allow)`.
pub fn popup(
    store: &Store,
    view: &View,
    painter: &mut Painter,
    clock: &dyn Fn() -> i64,
) -> io::Result<Outcome> {
    let conn = Connection::connect_to_env().map_err(io::Error::other)?;
    let (globals, mut queue) = registry_queue_init(&conn).map_err(io::Error::other)?;
    let qh = queue.handle();
    let compositor = CompositorState::bind(&globals, &qh).map_err(io::Error::other)?;
    let shell = LayerShell::bind(&globals, &qh).map_err(io::Error::other)?;
    let shm = Shm::bind(&globals, &qh).map_err(io::Error::other)?;
    let layout = Layout::new(view);
    let surface = compositor.create_surface(&qh);
    let layer = shell.create_layer_surface(&qh, surface, Layer::Overlay, Some("neomoon-sign"), None);
    layer.set_anchor(Anchor::empty());
    layer.set_keyboard_interactivity(KeyboardInteractivity::None);
    layer.set_size(layout.w, layout.h);
    layer.commit();
    let pool = SlotPool::new((layout.w * layout.h * 4 * 4) as usize, &shm).map_err(io::Error::other)?;
    let mut popup = Popup {
        registry: RegistryState::new(&globals),
        seats: SeatState::new(&globals, &qh),
        outputs: OutputState::new(&globals, &qh),
        shm,
        pool,
        layer,
        pointer: None,
        layout,
        scale: 1,
        configured: false,
        start: Instant::now(),
        hold: Hold::new(0),
        at: None,
        outcome: None,
        painted: None,
    };
    let id = &view.ask().id;
    loop {
        queue.flush().map_err(io::Error::other)?;
        if let Some(guard) = queue.prepare_read() {
            let mut fd = libc::pollfd { fd: guard.connection_fd().as_raw_fd(), events: libc::POLLIN, revents: 0 };
            // SAFETY: `fd` is one valid pollfd for the length of the call.
            let ready = unsafe { libc::poll(&mut fd, 1, TICK_MS) };
            if ready > 0 {
                guard.read().map_err(io::Error::other)?;
            }
        }
        queue.dispatch_pending(&mut popup).map_err(io::Error::other)?;
        if let Some(outcome) = popup.outcome.take() {
            return Ok(outcome);
        }
        let now = clock();
        if now > view.ask().expires || store.verdict(id).is_some() || store.get(id).is_none() {
            return Ok(Outcome::Gone);
        }
        if popup.configured && popup.on_allow() && popup.hold.confirmed(popup.now()) {
            return Ok(Outcome::Chose(Choice::Allow));
        }
        popup.paint(view, painter, view.ask().expires - now);
    }
}
