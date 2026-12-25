// Windows-owned trees and shared Node tools consumed by its build and verification entries.
// iOS templates are checked in their generated runtime, not as Windows sources.
export const sourceDirectories = ['apps/windows', 'apps/runtime', 'packages', 'scripts/windows', 'scripts/quickjs', 'scripts/shared', 'scripts/storage'];

export function isWindowsSource(path) {
  if (/(?:^|\/)(?:bin|obj|node_modules|\.git)(?:\/|$)/.test(path) ||
      /^packages\/[^/]+\/build(?:\/|$)/.test(path)) return false;
  return sourceDirectories.some(directory => path.startsWith(directory + '/'));
}
