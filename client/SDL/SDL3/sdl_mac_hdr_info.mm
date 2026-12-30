/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * The HDR state of the monitor a window is on, on macOS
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

#include "sdl_win32_refresh_rate.hpp"

#include <algorithm>

#import <Cocoa/Cocoa.h>

/* The guest draws SDR white at 203 nits (ITU-R BT.2408), which the presenter
 * shows as bright as the Mac's own white. So the peak depends on how many
 * times brighter than that the screen can get. */
bool sdl_win32_hdr_info(HWND window, WWDISPLAY_HDR_INFO* info)
{
	constexpr float white = 203.0f;
	auto screen = ((__bridge NSWindow*)window).screen;
	if (!screen)
		return false;
	const auto headroom =
	    static_cast<float>(screen.maximumPotentialExtendedDynamicRangeColorComponentValue);
	*info = { .flags = (headroom > 1.0f) ? WWDISPLAY_HDR_ON : 0u,
		      .sdrWhite = static_cast<UINT32>(white),
		      /* At low brightness the headroom gets higher than any content uses. */
		      .maxLuminance = static_cast<UINT32>(std::min(headroom * white, 1600.0f)),
		      .maxFullFrame = static_cast<UINT32>(white),
		      .minLuminance = 0,
		      /* Display P3, D65 */
		      .primaries = { 34000, 16000, 13250, 34500, 7500, 3000, 15635, 16450 } };
	return true;
}
