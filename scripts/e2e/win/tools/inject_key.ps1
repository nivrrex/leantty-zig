param(
  [int]$ProcessId = 0,
  [int]$Vk = 0,
  [int]$Char = 0,
  [int]$Mods = 0,
  [ValidateSet("keybd_event", "post")]
  [string]$Mode = "keybd_event"
)
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class KeyInjector {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint msg, IntPtr wp, IntPtr lp);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc callback, IntPtr param);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint processId);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  public static IntPtr FindWindow(uint processId) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h, param) => {
      uint owner;
      GetWindowThreadProcessId(h, out owner);
      if (owner == processId && IsWindowVisible(h)) {
        found = h;
        return false;
      }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  public static bool Post(IntPtr h, uint msg, int vk) {
    return PostMessageW(h, msg, (IntPtr)vk, IntPtr.Zero);
  }
}
'@

if ($Mode -eq "post") {
  $h = [KeyInjector]::FindWindow([uint32]$ProcessId)
  if ($h -eq [IntPtr]::Zero) {
    Write-Error "no visible window for process $ProcessId"
    exit 2
  }
  if ($Mods -band 1) { [void][KeyInjector]::Post($h, 0x100, 0x10) }
  if ($Mods -band 2) { [void][KeyInjector]::Post($h, 0x100, 0x11) }
  if ($Mods -band 4) { [void][KeyInjector]::Post($h, 0x100, 0x12) }
  [void][KeyInjector]::Post($h, 0x100, $Vk)
  if ($Char -gt 0) { [void][KeyInjector]::Post($h, 0x102, $Char) }
  [void][KeyInjector]::Post($h, 0x101, $Vk)
  if ($Mods -band 4) { [void][KeyInjector]::Post($h, 0x101, 0x12) }
  if ($Mods -band 2) { [void][KeyInjector]::Post($h, 0x101, 0x11) }
  if ($Mods -band 1) { [void][KeyInjector]::Post($h, 0x101, 0x10) }
} else {
  $vk = [byte]$Vk
  if ($Mods -band 1) { [KeyInjector]::keybd_event(0x10, 0, 0, [UIntPtr]::Zero) }
  if ($Mods -band 2) { [KeyInjector]::keybd_event(0x11, 0, 0, [UIntPtr]::Zero) }
  if ($Mods -band 4) { [KeyInjector]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero) }
  [KeyInjector]::keybd_event($vk, 0, 0, [UIntPtr]::Zero)
  [KeyInjector]::keybd_event($vk, 0, 2, [UIntPtr]::Zero)
  if ($Mods -band 4) { [KeyInjector]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero) }
  if ($Mods -band 2) { [KeyInjector]::keybd_event(0x11, 0, 2, [UIntPtr]::Zero) }
  if ($Mods -band 1) { [KeyInjector]::keybd_event(0x10, 0, 2, [UIntPtr]::Zero) }
}
