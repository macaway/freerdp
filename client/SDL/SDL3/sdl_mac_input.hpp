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

#pragma once

namespace sdl::mac
{
	/* In relative mode, the mouse's motion and wheel come from the device from here on, without
	 * macOS' acceleration. */
	void useRawMouse();

	/* Forwards the fingers on the trackpad as SDL finger events while the keyboard is captured, for
	 * the server's input stack to make gestures of. Gestures of three and more fingers only in full
	 * screen, where macOS can be kept from acting on them. With @raw every finger is forwarded, and
	 * the motion and scrolling macOS makes of them is dropped. False without the system's
	 * (private) trackpad interface. */
	[[nodiscard]] bool forwardTouchpad(bool raw);

	/* Starts and stops the forwarding with the focus, the keyboard grab and full screen. For the
	 * main thread, after each event. */
	void updateTouchpad();
} // namespace sdl::mac
