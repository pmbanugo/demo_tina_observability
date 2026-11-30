package main

import tina "../../../src"

Line_Opened :: struct {
	endpoint:   tina.Endpoint(Train_Dispatch),
	line_index: u32,
}

Station_Message :: union #no_nil { Line_Opened, Train_Departed }

Station_Summary :: struct {
	departure_count: u32,
	fault_count:     u32,
	restart_count:   u32,
}

Station_Protocol :: tina.Recorded_Isolate_Protocol(Station_Message, Station_Message, Station_Summary)
Station_Turn :: tina.Turn(Station_Protocol)

Line_Assignment :: struct {
	endpoint:     tina.Endpoint(Train_Dispatch),
	train_number: u32,
}

// The Station coordinates train dispatches across all Lines. Only its worker thread ever touches Station_State.
Station_State :: struct {
	lines:           [LINE_COUNT]Line_Assignment,
	dispatch_count:  u32,
	departure_count: u32,
	fault_count:     u32,
	restart_count:   u32,
}

start_station :: proc "contextless" (_: ^Station_State, turn: Station_Turn, _: tina.No_Start_Arguments) -> tina.Decision {
	return tina.await(turn)
}

handle_station_event :: proc "contextless" (state: ^Station_State, turn: Station_Turn, event: Station_Message) -> tina.Decision {
	line_index: u32
	switch message in event {
	case Line_Opened:
		line_index = message.line_index
		state.lines[line_index].endpoint = message.endpoint
		if train_number := state.lines[line_index].train_number; train_number != 0 {
			// This Line was mid-dispatch when it crashed: its supervisor restarted it, so re-send its train.
			state.restart_count += 1
			dispatch_train(state, turn, line_index, train_number)
			return tina.await(turn)
		}
	case Train_Departed:
		line_index = message.line_index
		state.departure_count += 1
		if state.departure_count == TRAIN_COUNT {
			// Every train has departed: record the final totals and ask the Runtime to shut down cleanly.
			summary := Station_Summary{
				departure_count = state.departure_count,
				fault_count     = state.fault_count,
				restart_count   = state.restart_count,
			}
			tina.record_application_activity(turn, summary)
			return tina.shutdown_runtime(turn, summary)
		}
	}
	if state.dispatch_count == TRAIN_COUNT {
		state.lines[line_index].train_number = 0
		return tina.await(turn)
	}
	state.dispatch_count += 1
	dispatch_train(state, turn, line_index, state.dispatch_count)
	return tina.await(turn)
}

dispatch_train :: proc "contextless" (state: ^Station_State, turn: Station_Turn, line_index, train_number: u32) {
	state.lines[line_index].train_number = train_number
	signal := Signal_State.Clear
	if line_index == 0 && state.fault_count < FAULT_COUNT {
		signal = .Failed
		state.fault_count += 1
	}
	_ = tina.send(turn, state.lines[line_index].endpoint, Train_Dispatch{train_number = train_number, signal = signal})
}
