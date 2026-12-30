/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * The vblank of the monitor a window is on, on macOS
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

#include "sdl_win32_vblank.hpp"

#import <Cocoa/Cocoa.h>
#import <CoreVideo/CoreVideo.h>

/* CADisplayLink, its replacement, needs a run loop, and has no clock for the
 * times between two refreshes. */
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

/* Core Video calls back for every refresh. AppKit is the main thread's, which
 * also outlives the window: it makes the link and lets it go. */
struct SdlWin32VBlank::Link
{
	std::mutex lock;
	SdlWin32VBlank* owner = nullptr; /* nullptr once it is gone */
	/* The main thread's. */
	CVDisplayLinkRef link = nullptr;
	id observer = nil;

	static CGDirectDisplayID displayOf(NSWindow* window)
	{
		return [window.screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
	}

	static CVReturn tick(CVDisplayLinkRef, const CVTimeStamp*, const CVTimeStamp* output,
	                     CVOptionFlags, CVOptionFlags*, void* context)
	{
		auto self = static_cast<Link*>(context);
		std::scoped_lock lock(self->lock);
		if (self->owner)
			self->owner->vblank(
			    static_cast<int64_t>(static_cast<double>(output->hostTime) * 1e9 /
			                         CVGetHostClockFrequency()));
		return kCVReturnSuccess;
	}
};

SdlWin32VBlank::SdlWin32VBlank(void* window) : _freq(1000000000), _link(std::make_shared<Link>())
{
	_link->owner = this;
	auto link = _link;
	auto nswindow = (__bridge NSWindow*)window;
	dispatch_async(dispatch_get_main_queue(), ^{
		if (CVDisplayLinkCreateWithCGDisplay(Link::displayOf(nswindow), &link->link) !=
		    kCVReturnSuccess)
			return;
		(void)CVDisplayLinkSetOutputCallback(link->link, &Link::tick, link.get());
		(void)CVDisplayLinkStart(link->link);
		link->observer = [NSNotificationCenter.defaultCenter
		    addObserverForName:NSWindowDidChangeScreenNotification
		                object:nswindow
		                 queue:nil
		            usingBlock:^(NSNotification*) {
			            {
				            std::scoped_lock lock(link->lock);
				            if (link->owner)
					            link->owner->reset();
			            }
			            (void)CVDisplayLinkSetCurrentCGDisplay(link->link,
			                                                   Link::displayOf(nswindow));
		            }];
	});
}

SdlWin32VBlank::~SdlWin32VBlank()
{
	auto link = _link;
	{
		std::scoped_lock lock(link->lock);
		link->owner = nullptr;
	}
	dispatch_async(dispatch_get_main_queue(), ^{
		if (link->observer)
			[NSNotificationCenter.defaultCenter removeObserver:link->observer];
		link->observer = nil;
		if (link->link)
		{
			(void)CVDisplayLinkStop(link->link);
			CVDisplayLinkRelease(link->link);
		}
	});
}
