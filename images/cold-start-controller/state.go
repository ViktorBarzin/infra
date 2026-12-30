package main

import (
	"context"
	"encoding/json"
	"maps"
	"strconv"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

// NSState is one held namespace in the state ConfigMap (status.state).
type NSState struct {
	Group      string `json:"group"`
	ReleasedAt Stamp  `json:"releasedAt"`
	ReadyAt    Stamp  `json:"readyAt"`
	Deadline   bool   `json:"deadline"`
}

// Rehearsal is the record of the last Rehearsal (rehearsal.trigger).
type Rehearsal struct {
	Namespaces  []string `json:"namespaces"`
	RequestedAt Stamp    `json:"requestedAt"`
	EndedAt     Stamp    `json:"endedAt"`
	Result      string   `json:"result"`
	// TriggerUID is the UID of the trigger this record came from. A trigger
	// with this UID left after EndedAt is a failed delete, not a new request.
	TriggerUID string `json:"triggerUID,omitempty"`
}

// State is ConfigMap cold-start-state. Every step reads it and is idempotent,
// so a restarted controller resumes where it stopped (detect.once).
type State struct {
	Phase                 string
	ColdStartKey          string
	ColdStartAt           Stamp
	Kind                  string
	HoldAt                Stamp
	HoldUntil             Stamp
	InfraReadyAt          Stamp
	ReleaseStartedAt      Stamp
	GroupReleaseStartedAt map[string]Stamp
	Budget                int
	Namespaces            map[string]*NSState
	Queue                 [][]string
	Rehearsal             *Rehearsal
	UpdatedAt             Stamp
}

// inFlight counts the namespaces released and not yet Ready, each for at
// most readyGrace after its release (pace.budget). It is derived from the
// saved times, so a restarted controller counts the same.
func (s *State) inFlight(now time.Time) int {
	n := 0
	for _, st := range s.Namespaces {
		if !st.ReleasedAt.IsZero() && st.ReadyAt.IsZero() && now.Sub(st.ReleasedAt.Time) < readyGrace {
			n++
		}
	}
	return n
}

func newState() State {
	return State{Phase: phaseIdle, Budget: 1, GroupReleaseStartedAt: map[string]Stamp{}, Namespaces: map[string]*NSState{}}
}

func mustJSON(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return string(b)
}

// data renders the state as the ConfigMap's keys, without updatedAt.
func (s State) data() map[string]string {
	queue := s.Queue
	if queue == nil {
		queue = [][]string{}
	}
	d := map[string]string{
		"phase":                 s.Phase,
		"coldStartKey":          s.ColdStartKey,
		"coldStartAt":           s.ColdStartAt.String(),
		"kind":                  s.Kind,
		"holdAt":                s.HoldAt.String(),
		"holdUntil":             s.HoldUntil.String(),
		"infraReadyAt":          s.InfraReadyAt.String(),
		"releaseStartedAt":      s.ReleaseStartedAt.String(),
		"groupReleaseStartedAt": mustJSON(s.GroupReleaseStartedAt),
		"budget":                strconv.Itoa(s.Budget),
		"namespaces":            mustJSON(s.Namespaces),
		"queue":                 mustJSON(queue),
		"rehearsal":             "",
	}
	if s.Rehearsal != nil {
		d["rehearsal"] = mustJSON(s.Rehearsal)
	}
	return d
}

func stateFromData(d map[string]string) State {
	s := newState()
	if p := d["phase"]; p == phaseHolding || p == phaseReleasing {
		s.Phase = p
	}
	s.ColdStartKey = d["coldStartKey"]
	s.ColdStartAt = parseStamp(d["coldStartAt"])
	s.Kind = d["kind"]
	s.HoldAt = parseStamp(d["holdAt"])
	s.HoldUntil = parseStamp(d["holdUntil"])
	s.InfraReadyAt = parseStamp(d["infraReadyAt"])
	s.ReleaseStartedAt = parseStamp(d["releaseStartedAt"])
	s.UpdatedAt = parseStamp(d["updatedAt"])
	if b, err := strconv.Atoi(d["budget"]); err == nil && b >= 0 {
		s.Budget = min(b, maxBudget)
	}
	_ = json.Unmarshal([]byte(d["groupReleaseStartedAt"]), &s.GroupReleaseStartedAt)
	_ = json.Unmarshal([]byte(d["namespaces"]), &s.Namespaces)
	_ = json.Unmarshal([]byte(d["queue"]), &s.Queue)
	if r := d["rehearsal"]; r != "" {
		var reh Rehearsal
		if json.Unmarshal([]byte(r), &reh) == nil {
			s.Rehearsal = &reh
		}
	}
	if s.GroupReleaseStartedAt == nil {
		s.GroupReleaseStartedAt = map[string]Stamp{}
	}
	if s.Namespaces == nil {
		s.Namespaces = map[string]*NSState{}
	}
	return s
}

// stateStore reads and writes ConfigMap cold-start-state. Terraform does not
// declare it, so the controller creates it.
type stateStore struct {
	kube      kubernetes.Interface
	namespace string
	saved     map[string]string
}

func (st *stateStore) load(ctx context.Context) (State, error) {
	cm, err := st.kube.CoreV1().ConfigMaps(st.namespace).Get(ctx, cmState, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return newState(), nil
	}
	if err != nil {
		return State{}, err
	}
	s := stateFromData(cm.Data)
	st.saved = s.data()
	return s, nil
}

// save writes the state when it changed since the last save.
func (st *stateStore) save(ctx context.Context, s *State, now time.Time) error {
	d := s.data()
	if maps.Equal(d, st.saved) {
		return nil
	}
	s.UpdatedAt = stampOf(now)
	full := maps.Clone(d)
	full["updatedAt"] = s.UpdatedAt.String()
	cms := st.kube.CoreV1().ConfigMaps(st.namespace)
	cm, err := cms.Get(ctx, cmState, metav1.GetOptions{})
	switch {
	case apierrors.IsNotFound(err):
		_, err = cms.Create(ctx, &corev1.ConfigMap{
			ObjectMeta: metav1.ObjectMeta{Name: cmState, Namespace: st.namespace},
			Data:       full,
		}, metav1.CreateOptions{})
	case err == nil:
		cm.Data = full
		_, err = cms.Update(ctx, cm, metav1.UpdateOptions{})
	}
	if err != nil {
		return err
	}
	st.saved = d
	return nil
}
