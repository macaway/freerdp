/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * Raw mouse and trackpad input on macOS
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include "sdl_mac_input.hpp"

#include <algorithm>
#include <cmath>
#include <map>
#include <vector>

#include <dlfcn.h>

#include <SDL3/SDL.h>

#include <freerdp/log.h>

#import <Cocoa/Cocoa.h>

#define TAG CLIENT_TAG("SDL.touchpad")

namespace
{
	/* A finger in a frame of the private MultitouchSupport.framework, as others have worked it
	 * out: there is no header. */
	struct Contact
	{
		int32_t frame;
		double timestamp;
		int32_t path; /* stays the same while the finger is down */
		int32_t state;
		int32_t fingerId;
		int32_t handId;
		float x; /* 0 to 1, from the lower left corner */
		float y;
		float unused[13];
		float density;
	};
	static_assert(sizeof(Contact) == 96);

	constexpr int32_t kStateMakeTouch = 3;
	constexpr int32_t kStateTouching = 4;

	using Device = const void*;
	using FrameCallback = int (*)(Device, const Contact*, int, double, int);

	struct
	{
		CFArrayRef (*createList)();
		int (*getSize)(Device, int*, int*);
		void (*addCallback)(Device, FrameCallback);
		void (*removeCallback)(Device, FrameCallback);
		int (*start)(Device, int);
		int (*stop)(Device);
	} s_mt;

	struct Finger
	{
		SDL_FingerID id;
		SDL_FPoint pos;
	};

	constexpr SDL_TouchID kTouchID = 0x4652445054504144ULL; /* "FRDPTPAD" */

	/* All of this belongs to the main thread. */
	bool s_enabled = false;
	bool s_raw = false;
	bool s_fullscreen = false;   /* macOS' own gestures are blocked */
	SDL_WindowID s_windowID = 0; /* gets the fingers, 0 if they are macOS' */
	std::map<SDL_FingerID, SDL_FPoint> s_down;

	void pushFinger(SDL_EventType type, SDL_FingerID id, const SDL_FPoint& pos)
	{
		SDL_Event ev{};
		ev.tfinger.type = type;
		ev.tfinger.timestamp = SDL_GetTicksNS();
		ev.tfinger.touchID = kTouchID;
		ev.tfinger.fingerID = id;
		ev.tfinger.x = pos.x;
		ev.tfinger.y = pos.y;
		ev.tfinger.pressure = 1.0f;
		ev.tfinger.windowID = s_windowID;
		SDL_PushEvent(&ev);
	}

	/* The fingers that are on the trackpad now. */
	void handleFrame(std::vector<Finger> fingers)
	{
		const size_t gesture = 3;
		if ((fingers.size() < (s_raw ? 1 : gesture)) ||
		    (!s_fullscreen && (fingers.size() >= gesture)))
			fingers.clear();

		for (auto it = s_down.begin(); it != s_down.end();)
		{
			const auto id = it->first;
			if (std::any_of(fingers.begin(), fingers.end(),
			                [id](const Finger& f) { return f.id == id; }))
			{
				++it;
				continue;
			}
			pushFinger(SDL_EVENT_FINGER_UP, id, it->second);
			it = s_down.erase(it);
		}
		for (const auto& f : fingers)
		{
			const bool isNew = s_down.insert_or_assign(f.id, f.pos).second;
			pushFinger(isNew ? SDL_EVENT_FINGER_DOWN : SDL_EVENT_FINGER_MOTION, f.id, f.pos);
		}
	}

	/* On a thread of the framework. */
	int onFrame(Device, const Contact* contacts, int count, double, int)
	{
		std::vector<Finger> fingers;
		for (int i = 0; i < count; i++)
		{
			const auto& c = contacts[i];
			if ((c.state == kStateMakeTouch) || (c.state == kStateTouching))
				fingers.push_back({ static_cast<SDL_FingerID>(c.path),
				                    { std::clamp(c.x, 0.0f, 1.0f),
				                      std::clamp(1.0f - c.y, 0.0f, 1.0f) } });
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			if (s_windowID != 0)
				handleFrame(fingers);
		});
		return 0;
	}

	/* The devices are looked up on every start, so that one that was connected later, or was lost
	 * while the Mac slept, works after the next focus change. */
	void listen(bool enable)
	{
		/* Kept after a stop: the framework may still be in a callback. */
		static NSArray* devices = nil;
		if (enable)
			devices = CFBridgingRelease(s_mt.createList());
		for (id device in devices)
		{
			const auto dev = (__bridge Device)device;
			int w = 0;
			int h = 0;
			/* A Magic Mouse is a multitouch device too, but higher than wide. */
			if ((s_mt.getSize(dev, &w, &h) != 0) || (w <= h))
				continue;
			if (enable)
			{
				s_mt.addCallback(dev, onFrame);
				s_mt.start(dev, 0);
			}
			else
			{
				s_mt.removeCallback(dev, onFrame);
				s_mt.stop(dev);
			}
		}
	}

	/* Mission Control and the swipes between spaces do not work while an app hides the Dock and
	 * turns process switching off. */
	void setPresentation(SDL_Window* window, bool fullscreen, bool captured)
	{
		NSApplicationPresentationOptions options = NSApplicationPresentationDefault;
		if (fullscreen && captured)
			options = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar |
			          NSApplicationPresentationDisableProcessSwitching;
		else if (fullscreen)
		{
			options =
			    NSApplicationPresentationAutoHideDock | NSApplicationPresentationAutoHideMenuBar;
			/* SDL keeps the window above the Dock and the menu bar. */
			NSWindow* win = (__bridge NSWindow*)SDL_GetPointerProperty(
			    SDL_GetWindowProperties(window), SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, nullptr);
			if (win.level != NSNormalWindowLevel)
				win.level = NSNormalWindowLevel;
		}
		if (NSApp.presentationOptions != options)
			NSApp.presentationOptions = options;
	}

	void SDLCALL rawMotion(void*, Uint64, SDL_Window* window, SDL_MouseID, float* x, float* y)
	{
		constexpr NSEventMask motion = NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged |
		                               NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDragged;
		NSEvent* ev = NSApp.currentEvent;
		if (!ev || !(NSEventMaskFromType(ev.type) & motion))
			return;

		/* The server makes its own motion of the fingers it gets. */
		if (!s_down.empty() && (ev.subtype == NSEventSubtypeTouch))
		{
			*x = 0.0f;
			*y = 0.0f;
			return;
		}

		const auto cg = ev.CGEvent;
		const auto dx = CGEventGetDoubleValueField(cg, kCGEventUnacceleratedPointerMovementX);
		const auto dy = CGEventGetDoubleValueField(cg, kCGEventUnacceleratedPointerMovementY);
		/* Events other programs make do not have them. */
		if ((dx == 0.0) && (dy == 0.0))
			return;
		/* The motion is scaled to pixels later: one step of the mouse is one pixel. */
		const float density = SDL_GetWindowPixelDensity(window);
		*x = static_cast<float>(dx) / ((density > 0.0f) ? density : 1.0f);
		*y = static_cast<float>(dy) / ((density > 0.0f) ? density : 1.0f);
	}

	/* Replaces macOS' accelerated scrolling with the notches the wheel turned. Trackpads and Magic
	 * Mice keep theirs, they have no notches. */
	void rawWheel(SDL_MouseWheelEvent& wheel, NSEvent* ev)
	{
		/* kCGScrollWheelEventRawDeltaAxis1 and 2, which the macOS 14 SDK does not have */
		constexpr auto rawDeltaY = static_cast<CGEventField>(178);
		constexpr auto rawDeltaX = static_cast<CGEventField>(177);

		const auto cg = ev.CGEvent;
		const auto x = std::abs(CGEventGetDoubleValueField(cg, rawDeltaX));
		const auto y = std::abs(CGEventGetDoubleValueField(cg, rawDeltaY));
		/* Events other programs make do not have them. */
		if (ev.hasPreciseScrollingDeltas || ((x == 0.0) && (y == 0.0)))
			return;
		/* The sign fits wheel.direction. With Shift, macOS has it on the other axis. */
		const auto sign = ev.deltaX + ev.deltaY;
		wheel.x = static_cast<float>(-std::copysign(x, sign));
		wheel.y = static_cast<float>(std::copysign(y, sign));
	}

	/* Makes the wheel raw in relative mode. Drops the scrolling macOS makes of forwarded fingers,
	 * with its momentum after they lifted. */
	bool SDLCALL filterWheel(void*, SDL_Event* event)
	{
		static bool forwarded = false;
		if (event->type != SDL_EVENT_MOUSE_WHEEL)
			return true;
		NSEvent* ev = NSApp.currentEvent;
		if (!ev || (ev.type != NSEventTypeScrollWheel))
			return true;
		if (SDL_GetWindowRelativeMouseMode(SDL_GetWindowFromID(event->wheel.windowID)))
			rawWheel(event->wheel, ev);
		if (ev.phase & (NSEventPhaseMayBegin | NSEventPhaseBegan))
			forwarded = !s_down.empty();
		const bool gesture = (ev.phase | ev.momentumPhase) != NSEventPhaseNone;
		return !gesture || !(forwarded || !s_down.empty());
	}
} // namespace

/* In relative mode the server knows where a click is, and the cursor is only for show. On the edge of
 * the window, Cocoa takes the click for its frame: it resizes or activates the window, and SDL gets it
 * late or not at all. So the clicks go to SDL directly. */
static NSEvent* clickDirectly(NSEvent* ev)
{
	static uint64_t pressed = 0;
	const uint64_t button = 1ull << (ev.buttonNumber & 63);
	const bool down = (NSEventMaskFromType(ev.type) &
	                   (NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown |
	                    NSEventMaskOtherMouseDown)) != 0;
	NSView* view = ev.window.contentView;
	if (down)
	{
		SDL_Window* window = SDL_GetMouseFocus();
		if (!view || !window || !SDL_GetWindowRelativeMouseMode(window) ||
		    (ev.window != (__bridge NSWindow*)SDL_GetPointerProperty(
		                      SDL_GetWindowProperties(window),
		                      SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, nullptr)))
			return ev;
		pressed |= button;
	}
	else
	{
		/* The release goes where the press went. */
		if (!view || !(pressed & button))
			return ev;
		pressed &= ~button;
	}

	switch (ev.type)
	{
		case NSEventTypeLeftMouseDown:
			[view mouseDown:ev];
			break;
		case NSEventTypeLeftMouseUp:
			[view mouseUp:ev];
			break;
		case NSEventTypeRightMouseDown:
			[view rightMouseDown:ev];
			break;
		case NSEventTypeRightMouseUp:
			[view rightMouseUp:ev];
			break;
		case NSEventTypeOtherMouseDown:
			[view otherMouseDown:ev];
			break;
		default:
			[view otherMouseUp:ev];
			break;
	}
	return nil;
}

void sdl::mac::useRawMouse()
{
	[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp |
	                                              NSEventMaskRightMouseDown |
	                                              NSEventMaskRightMouseUp |
	                                              NSEventMaskOtherMouseDown |
	                                              NSEventMaskOtherMouseUp
	                                      handler:^NSEvent*(NSEvent* ev) {
		                                      return clickDirectly(ev);
	                                      }];
	SDL_SetRelativeMouseTransform(rawMotion, nullptr);
	SDL_SetEventFilter(filterWheel, nullptr);
}

bool sdl::mac::forwardTouchpad(bool raw)
{
	void* lib = dlopen(
	    "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY);
	if (!lib)
		return false;
	const auto load = [lib](auto& fn, const char* name)
	{
		fn = reinterpret_cast<std::remove_reference_t<decltype(fn)>>(dlsym(lib, name));
		return fn != nullptr;
	};
	if (!load(s_mt.createList, "MTDeviceCreateList") ||
	    !load(s_mt.getSize, "MTDeviceGetSensorSurfaceDimensions") ||
	    !load(s_mt.addCallback, "MTRegisterContactFrameCallback") ||
	    !load(s_mt.removeCallback, "MTUnregisterContactFrameCallback") ||
	    !load(s_mt.start, "MTDeviceStart") || !load(s_mt.stop, "MTDeviceStop"))
		return false;

	s_enabled = true;
	s_raw = raw;
	return true;
}

void sdl::mac::updateTouchpad()
{
	if (!s_enabled)
		return;

	SDL_Window* window = SDL_GetKeyboardFocus();
	const auto flags = window ? SDL_GetWindowFlags(window) : 0;
	const bool captured = (flags & SDL_WINDOW_KEYBOARD_GRABBED) != 0;
	const bool fullscreen = (flags & SDL_WINDOW_FULLSCREEN) != 0;
	const SDL_WindowID id = (captured && (fullscreen || s_raw)) ? SDL_GetWindowID(window) : 0;

	if (id != s_windowID)
	{
		handleFrame({});
		if ((id == 0) != (s_windowID == 0))
			listen(id != 0);
		s_windowID = id;
	}
	s_fullscreen = fullscreen && captured;
	setPresentation(window, fullscreen, captured);
}
