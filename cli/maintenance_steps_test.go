package main

import (
	"bytes"
	"context"
	"errors"
	"strings"
	"testing"
)

// stepProbe builds an mtStep whose funcs append to calls.
func stepProbe(name, app string, done bool, runErr, checkErr error, calls *[]string) mtStep {
	return mtStep{
		Name: name,
		App:  app,
		Done: func(context.Context) (bool, error) {
			*calls = append(*calls, "done:"+name)
			return done, nil
		},
		Run: func(context.Context) error {
			*calls = append(*calls, "run:"+name)
			return runErr
		},
		Check: func(context.Context) error {
			*calls = append(*calls, "check:"+name)
			return checkErr
		},
	}
}

func TestMtRunSteps_StartOrder_RunsCheckRecordInOrder(t *testing.T) {
	var calls []string
	steps := []mtStep{
		stepProbe("a", "", false, nil, nil, &calls),
		stepProbe("b", "ns.app", false, nil, nil, &calls),
	}
	record := func(s mtStep) error { calls = append(calls, "record:"+s.Name); return nil }
	if err := mtRunSteps(context.Background(), steps, record, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	want := "done:a run:a check:a record:a done:b run:b check:b record:b"
	if got := strings.Join(calls, " "); got != want {
		t.Fatalf("calls\n got %s\nwant %s", got, want)
	}
}

func TestMtRunSteps_StartResumable_SkipsDoneSteps(t *testing.T) {
	var calls []string
	steps := []mtStep{
		stepProbe("a", "", true, nil, nil, &calls),
		stepProbe("b", "", false, nil, nil, &calls),
	}
	record := func(s mtStep) error { calls = append(calls, "record:"+s.Name); return nil }
	if err := mtRunSteps(context.Background(), steps, record, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	// A done step is recorded but never run.
	want := "done:a record:a done:b run:b check:b record:b"
	if got := strings.Join(calls, " "); got != want {
		t.Fatalf("calls\n got %s\nwant %s", got, want)
	}
}

func TestMtRunSteps_StartOrder_FailureNamesStepAndAppAndStops(t *testing.T) {
	var calls []string
	boom := errors.New("boom")
	steps := []mtStep{
		stepProbe("a", "", false, nil, nil, &calls),
		stepProbe("copy-db", "tatkovagradina.tatkovagradina", false, nil, boom, &calls),
		stepProbe("c", "", false, nil, nil, &calls),
	}
	record := func(s mtStep) error { calls = append(calls, "record:"+s.Name); return nil }
	err := mtRunSteps(context.Background(), steps, record, &bytes.Buffer{})
	if !errors.Is(err, boom) {
		t.Fatalf("err = %v, want wrapping boom", err)
	}
	if !strings.Contains(err.Error(), "step copy-db (tatkovagradina.tatkovagradina)") {
		t.Fatalf("err %q does not name step and app", err)
	}
	for _, c := range calls {
		if c == "record:copy-db" || strings.HasSuffix(c, ":c") {
			t.Fatalf("ran past the failed step: %v", calls)
		}
	}
}

func TestMtRunSteps_WindowWideStepNamesWindow(t *testing.T) {
	var calls []string
	steps := []mtStep{stepProbe("wake", "", false, errors.New("x"), nil, &calls)}
	err := mtRunSteps(context.Background(), steps, func(mtStep) error { return nil }, &bytes.Buffer{})
	if err == nil || !strings.Contains(err.Error(), "step wake (window)") {
		t.Fatalf("err = %v", err)
	}
}

func TestMtRunSteps_NilFuncsAreSkipped(t *testing.T) {
	ran := false
	steps := []mtStep{{Name: "x", Run: func(context.Context) error { ran = true; return nil }}}
	if err := mtRunSteps(context.Background(), steps, nil, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	if !ran {
		t.Fatal("Run not called")
	}
}
