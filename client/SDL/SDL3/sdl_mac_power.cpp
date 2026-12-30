/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * macOS power assertions for what the weaselway session inhibits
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

#include "sdl_win32_power.hpp"

#include <mutex>

#include <IOKit/pwr_mgt/IOPMLib.h>

#include <freerdp/channels/wwdisplay.h>
#include <freerdp/log.h>

#define TAG CLIENT_TAG("sdl.mac.power")

static void hold(CFStringRef type, IOPMAssertionID& id, bool want)
{
	if (want == (id != kIOPMNullAssertionID))
		return;
	if (!want)
	{
		IOPMAssertionRelease(id);
		id = kIOPMNullAssertionID;
		return;
	}
	const auto rc = IOPMAssertionCreateWithName(
	    type, kIOPMAssertionLevelOn, CFSTR("The Weaselway desktop asks to stay awake"), &id);
	if (rc != kIOReturnSuccess)
	{
		WLog_WARN(TAG, "IOPMAssertionCreateWithName: 0x%08x", static_cast<unsigned>(rc));
		id = kIOPMNullAssertionID;
	}
}

void sdl_win32_power_inhibit(uint32_t flags)
{
	static std::mutex mutex;
	static IOPMAssertionID system = kIOPMNullAssertionID;
	static IOPMAssertionID display = kIOPMNullAssertionID;

	std::scoped_lock lock(mutex);
	hold(kIOPMAssertPreventUserIdleSystemSleep, system, (flags & WWDISPLAY_INHIBIT_SYSTEM) != 0);
	hold(kIOPMAssertPreventUserIdleDisplaySleep, display,
	     (flags & WWDISPLAY_INHIBIT_DISPLAY) != 0);
}
