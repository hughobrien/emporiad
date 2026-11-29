package exporter

// The weather station: outdoor temperature from a station shared on
// ambientweather.net, pushed beside the energy data as weatherName with
// source="ambient". It is optional (Config.Station nil: off) and kept apart
// from the energy code so it can go without touching it.
//
// To remove it: delete this file, station_test.go and internal/weather; then
// fix what the compiler names (the e.station hooks in exporter.go, weatherName
// in Pushed and readings, the flag in cmd/emporiad), drop "weather" from
// stages, ambientStation from nix/module.nix, and the station's lines in
// AGENTS.md, README.md and grafana/emporiad.json.

import (
	"context"
	"fmt"
	"time"

	"github.com/hughobrien/emporiad/internal/promwrite"
	"github.com/hughobrien/emporiad/internal/weather"
)

// Weather is the part of weather.Ambient the exporter uses.
type Weather interface {
	Readings(ctx context.Context, from, to time.Time) ([]weather.Reading, error)
}

// weatherName is the outdoor temperature series.
const weatherName = "weather_temperature_celsius"

// stationSource is the station's source label.
const stationSource = "ambient"

// stationReading is how /metrics serves the newest station sample.
var stationReading = reading{
	help:   "Outdoor temperature at the sample's time, from a weather station's own reading (source ambient).",
	labels: []string{"source"},
}

// stationSettle is how long after a stretch of station time a reading can
// still turn up: a fetch whose end is older than this has all there is, so
// targets move past it even if it was empty (before the station existed, or
// while it was off).
const stationSettle = time.Hour

// station is the feed and how far each target has got with it. It is owned
// by the poll loop.
type station struct {
	src  Weather
	back time.Duration       // how far back to start for a target that has none
	span time.Duration       // the most fetched in one poll, so a backfill comes in steps
	at   map[*sink]time.Time // each target's newest reading, held or about to be (or the end of a fetch that had none)
}

// newStation returns nil when cfg has no station.
func newStation(cfg Config) *station {
	if cfg.Station == nil {
		return nil
	}
	st := &station{src: cfg.Station, back: cfg.StationBack, span: cfg.StationSpan, at: map[*sink]time.Time{}}
	if st.back == 0 {
		st.back = weather.AmbientKeeps
	}
	if st.span == 0 {
		st.span = 7 * 24 * time.Hour
	}
	return st
}

// resume asks the target where the station's readings end. They are every
// five minutes, which Newest finds exactly but only over 30 days (the store
// caps a subquery's points); past that, NewestHourly finds the newest reading
// on the hour, and the station starts an hour after it: up to an hour lost at
// the edge of an outage that long, rather than readings resent, which
// VictoriaMetrics would keep twice.
func (st *station) resume(ctx context.Context, e *Exporter, s *sink) error {
	sel := fmt.Sprintf(`%s{job=%q,instance="",source=%q}`, weatherName, e.cfg.Job, stationSource)
	start := e.now().UTC().Add(-st.back).Truncate(time.Hour)
	t, ok, err := s.Store.Newest(ctx, sel, 30*24*time.Hour)
	if err == nil && !ok {
		t, ok, err = s.Store.NewestHourly(ctx, sel, st.back+30*24*time.Hour)
		t = t.Add(time.Hour)
	}
	if err != nil {
		return err
	}
	if ok && t.After(start) {
		start = t
	}
	st.at[s] = start
	return nil
}

// poll sends each target the readings newer than the newest it holds, up to
// now (or the span), in one fetch from the furthest behind. It does not
// change whether the poll counts as a success: the weather is not Emporia,
// and its errors have a stage of their own.
func (st *station) poll(ctx context.Context, e *Exporter) {
	sinks := e.ready()
	if len(sinks) == 0 {
		return
	}
	now := e.now().UTC()
	from := st.at[sinks[0]]
	for _, s := range sinks {
		if st.at[s].Before(from) {
			from = st.at[s]
		}
	}
	to := now
	if to.Sub(from) > st.span {
		to = from.Add(st.span)
	}
	rs, err := st.src.Readings(ctx, from, to)
	if err != nil {
		e.fail("weather", fmt.Errorf("%s: %w", stationSource, err))
		return
	}
	// Past the span's end nothing more will come: move every target that
	// far, so a stretch with no readings is not asked again.
	var settled time.Time
	if to.Before(now.Add(-stationSettle)) {
		settled = to
	}
	if len(rs) == 0 && settled.IsZero() {
		return
	}
	var series []promwrite.Series
	newest := settled
	if len(rs) > 0 {
		s := promwrite.Series{Labels: map[string]string{"__name__": weatherName, "job": e.cfg.Job, "source": stationSource}}
		for _, r := range rs {
			s.Samples = append(s.Samples, promwrite.Sample{T: r.T, V: r.Celsius})
		}
		series = []promwrite.Series{s}
		e.remember(series)
		if t := rs[len(rs)-1].T; t.After(newest) {
			newest = t
		}
	}
	for _, k := range sinks {
		if !st.at[k].Before(newest) {
			continue
		}
		send := after(series, st.at[k])
		if len(send) == 0 {
			st.at[k] = newest
			continue
		}
		if done, _ := e.write(ctx, k, send); done { // refused counts as done, as for the energy data
			st.at[k] = newest
		}
	}
}
