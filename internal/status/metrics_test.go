package status

import (
	"testing"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/stretchr/testify/require"
)

func countSeries(c prometheus.Collector) int {
	ch := make(chan prometheus.Metric, 100)
	c.Collect(ch)
	close(ch)
	return len(ch)
}

func TestClearTempoStackMetricsDeletesSeries(t *testing.T) {
	updateMetrics(metricTempoStackStatusCondition, nil, "ns", "deleted")
	updateMetrics(metricTempoStackStatusCondition, nil, "ns", "kept")
	before := countSeries(metricTempoStackStatusCondition)

	ClearTempoStackMetrics("ns", "deleted")
	require.Equal(t, before/2, countSeries(metricTempoStackStatusCondition))

	ClearTempoStackMetrics("ns", "kept")
	require.Equal(t, 0, countSeries(metricTempoStackStatusCondition))
}
