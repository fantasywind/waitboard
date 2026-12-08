// IANA zone offsets without a time zone database of our own: the host's `Intl` knows them (Node and Workers both have it).
/** UTC offset in minutes of an IANA zone at `atMs`, or null when the zone is unknown (the engine judges quiet hours with this). */
export function zoneOffsetMinutes(zone: string, atMs: number): number | null {
  try {
    const part = new Intl.DateTimeFormat('en-US', { timeZone: zone, timeZoneName: 'longOffset' })
      .formatToParts(new Date(atMs))
      .find((p) => p.type === 'timeZoneName')?.value;
    if (part === undefined) return null;
    if (part === 'GMT') return 0;
    const m = /^GMT([+-])(\d{2}):(\d{2})$/.exec(part);
    if (m === null) return null;
    return (m[1] === '-' ? -1 : 1) * (Number(m[2]) * 60 + Number(m[3]));
  } catch {
    return null;
  }
}
