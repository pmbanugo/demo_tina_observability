package main

import tina "../../../src"

SHARD_COUNT :: #config(SHARD_COUNT, 2)
LINE_COUNT :: #config(LINE_COUNT, max(2, SHARD_COUNT))
TRAIN_COUNT :: #config(TRAIN_COUNT, max(6, LINE_COUNT))
DEPARTURE_DELAY_MS :: #config(DEPARTURE_DELAY_MS, 25)
FAULT_COUNT :: #config(FAULT_COUNT, 0)
RESTART_COUNT_MAX :: #config(RESTART_COUNT_MAX, 3)
RECORDING_OUTPUT :: #config(RECORDING_OUTPUT, "stderr")

RESTART_WINDOW_NS :: u64(5 * tina.MONOTONIC_SECOND)

main :: proc() {
	// 1. Define the actors (Isolates) and place each Line under a One_For_One supervisor on its worker thread (Shard).
	//    If a Line faults within RESTART_COUNT_MAX, its supervisor replaces it automatically; exceed that budget and
	//    Tina's Health Monitor thread terminates the process with exit code 71 so the OS supervisor can take over.
	station_definition, _ := tina.define_isolate(start_station, handle_station_event)
	station_deployment, _ := tina.deploy_isolate(station_definition)
	station_isolate, station_reference, _ := tina.bind_runtime_static_isolate(station_deployment)

	static_isolates := [1 + LINE_COUNT]tina.Runtime_Static_Isolate{0 = station_isolate}
	line_definition, _ := tina.define_isolate(start_line, handle_line_event)
	timer_capacities := [1]tina.Timer_Dedicated_Capacity{tina.make_timer_dedicated_capacity(Departure_Timer)}
	restart_policy := tina.Supervision_Restart_Policy{tag = .Restart_Disabled}
	if RESTART_COUNT_MAX > 0 {
		restart_policy = {restart_window_ns = RESTART_WINDOW_NS, restart_count_max = RESTART_COUNT_MAX, tag = .Restart_Window_Limited}
	}

	line_index: u32
	for shard_index in 0 ..< SHARD_COUNT {
		shard_line_count := LINE_COUNT / SHARD_COUNT + (1 if shard_index < LINE_COUNT % SHARD_COUNT else 0)
		group, _ := tina.configure_runtime_supervision_group(.One_For_One, restart_policy)
		for _ in 0 ..< shard_line_count {
			line_deployment, _ := tina.deploy_isolate(
				line_definition,
				Line_Start_Arguments{station = station_reference, line_index = line_index},
				timer_capacities = timer_capacities[:],
			)
			static_isolates[1 + line_index], _, _ = tina.bind_runtime_static_isolate(
				line_deployment, tina.Runtime_Shard_Index(shard_index), .Permanent, group,
			)
			line_index += 1
		}
	}

	// 2. Pre-allocate all memory once up front — zero heap allocations happen while running —
	//    and stream flight-recorder events on a dedicated background thread (stderr by default).
	declaration := tina.Runtime_Configuration_Declaration{
		default_shard   = {idle_limits = {policy = .Park}},
		static_isolates = static_isolates[:],
	}
	configure_recording_output(&declaration)

	configuration: tina.Allocated_Runtime_Configuration
	_ = tina.prepare_allocated_runtime_configuration(&configuration, &declaration).(tina.Allocated_Runtime_Configuration_Prepared)
	defer tina.release_allocated_runtime_configuration(&configuration)

	// 3. Start the worker threads and wait until the Station triggers a clean shutdown.
	runtime: tina.Runtime
	_ = tina.start_runtime(&runtime, &configuration.configuration).(tina.Runtime_Started)
	tina.wait_runtime_finalization(&runtime)

	// 4. Join all threads (after remaining log records finish flushing) and verify every train departed.
	tina.finalize_runtime(&runtime)
	summary: Station_Summary
	_ = tina.project_runtime_shutdown_output(&runtime, &summary).(tina.Runtime_Shutdown_Output_Projected)
	assert(summary.departure_count == TRAIN_COUNT)
}

when tina.RUNTIME_RECORDING_PROFILE != .Disabled {
	configure_recording_output :: proc(declaration: ^tina.Runtime_Configuration_Declaration) {
		switch RECORDING_OUTPUT {
		case "none":
			return
		case "stderr":
			declaration.recording_output_binding, _ = tina.bind_runtime_recording_output_to_standard_error()
		case "stdout":
			declaration.recording_output_binding, _ = tina.bind_runtime_recording_output_to_standard_output()
		case:
			binding, bound := tina.bind_runtime_recording_output_to_new_file(RECORDING_OUTPUT)
			assert(bound == .Bound, "RECORDING_OUTPUT must be stderr, stdout, none, or a new /... file path")
			declaration.recording_output_binding = binding
		}
	}
} else {
	configure_recording_output :: proc(_: ^tina.Runtime_Configuration_Declaration) {}
}
