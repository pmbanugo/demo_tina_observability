package main

import tina "../../../src"

Line_Fault :: enum u8 {
	Signal_Failure = 1,
}

Signal_State :: enum {
	Clear,
	Failed,
}

Departure_Timer :: struct {}

Train_Dispatch :: struct {
	train_number: u32,
	signal:       Signal_State,
}

Line_Start_Arguments :: struct {
	station:    tina.Runtime_Static_Reference(Station_Message),
	line_index: u32,
}

Line_Event :: union #no_nil { Train_Dispatch, tina.Timer_Elapsed(Departure_Timer) }

// Instead of formatting strings on worker threads, a Line emits small typed values to Tina's runtime recorder.
Train_Boarded :: struct { line_index, train_number: u32 }
Train_Departed :: struct { line_index, train_number: u32 }
Line_Faulted :: struct { line_index, train_number: u32, reason: Line_Fault }
Line_Record :: union #no_nil { Train_Boarded, Train_Departed, Line_Faulted }

Line_Protocol :: tina.Recorded_Isolate_Protocol(Train_Dispatch, Line_Event, Line_Record)
Line_Turn :: tina.Turn(Line_Protocol)

// Each Line is an Isolate: an actor pinned to one worker thread (Shard), so its state needs no locks.
Line_State :: struct {
	station:    tina.Endpoint(Station_Message),
	timer:      tina.Timer(Departure_Timer),
	dispatch:   Train_Dispatch,
	line_index: u32,
}

// "contextless" guarantees at compile time that handlers never allocate on the heap or call a blocking logger.
start_line :: proc "contextless" (state: ^Line_State, turn: Line_Turn, start: Line_Start_Arguments) -> tina.Decision {
	station, available := tina.resolve_static_endpoint(turn, start.station)
	if !available do return tina.await(turn)
	state.station = station
	state.timer = tina.resolve_timer(turn, Departure_Timer)
	state.line_index = start.line_index
	// On boot or after a supervised restart, send this Line's fresh address (Endpoint) to the Station.
	_ = tina.send(turn, state.station, Line_Opened{endpoint = tina.self_endpoint(turn), line_index = state.line_index})
	return tina.await(turn)
}

handle_line_event :: proc "contextless" (state: ^Line_State, turn: Line_Turn, event: Line_Event) -> tina.Decision {
	switch value in event {
	case Train_Dispatch:
		state.dispatch = value
		tina.record_application_activity_verbose(turn, Train_Boarded{
			line_index   = state.line_index,
			train_number = value.train_number,
		})
		tina.arm_timer(turn, state.timer, DEPARTURE_DELAY_MS * tina.MONOTONIC_MILLISECOND)
	case tina.Timer_Elapsed(Departure_Timer):
		if state.dispatch.signal == .Failed {
			tina.record_application_activity(turn, Line_Faulted{
				line_index   = state.line_index,
				train_number = state.dispatch.train_number,
				reason       = .Signal_Failure,
			})
			// Fail fast: return a typed fault so this Line's supervisor can spin up a clean replacement.
			return tina.fault(turn, Line_Fault.Signal_Failure)
		}
		state.timer = tina.resolve_elapsed_timer(turn, value).timer
		departed := Train_Departed{line_index = state.line_index, train_number = state.dispatch.train_number}
		tina.record_application_activity(turn, departed)
		_ = tina.send(turn, state.station, departed)
	}
	return tina.await(turn)
}
