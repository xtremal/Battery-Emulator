#include "RJXZS-BMS.h"
#include "../battery/BATTERIES.h"
#include "../communication/can/comm_can.h"
#include "../datalayer/datalayer.h"
#include "../devboard/utils/events.h"
#include "../devboard/utils/logging.h"

void RjxzsBms::update_values() {

  datalayer.battery.status.real_soc = battery_capacity_percentage * 100;
  if (battery_capacity_percentage == 0) {
    //SOC% not available. Raise warning event if we go too long without SOC
    timespent_without_soc++;
    if (timespent_without_soc > FIVE_MINUTES) {
      set_event(EVENT_SOC_UNAVAILABLE, 0, battery_index);
    }
  } else {  //SOC is available, stop counting and clear error
    timespent_without_soc = 0;
    clear_event(EVENT_SOC_UNAVAILABLE, battery_index);
  }

  datalayer.battery.status.remaining_capacity_Wh = static_cast<uint32_t>(
      (static_cast<double>(datalayer.battery.status.real_soc) / 10000) * datalayer.battery.info.total_capacity_Wh);

  //datalayer.battery.status.soh_pptt;  // This BMS does not have a SOH% formula

  datalayer.battery.status.voltage_dV = total_voltage;

  if (charging_active) {
    datalayer.battery.status.current_dA = total_current;
  } else if (discharging_active) {
    datalayer.battery.status.current_dA = -total_current;
  } else {  //No direction data. Should never occur, but send current as charging, better than nothing
    datalayer.battery.status.current_dA = total_current;
  }

  // Charge power is manually set. Inverter function will ramp it down at higher SOC%
  datalayer.battery.status.max_charge_power_W = datalayer.battery.status.override_charge_power_W;

  // Discharge power is manually set
  datalayer.battery.status.max_discharge_power_W = datalayer.battery.status.override_discharge_power_W;

  uint16_t temperatures[] = {
      module_1_temperature,  module_2_temperature,  module_3_temperature,  module_4_temperature,
      module_5_temperature,  module_6_temperature,  module_7_temperature,  module_8_temperature,
      module_9_temperature,  module_10_temperature, module_11_temperature, module_12_temperature,
      module_13_temperature, module_14_temperature, module_15_temperature, module_16_temperature};

  uint16_t min_temp = std::numeric_limits<uint16_t>::max();
  uint16_t max_temp = 0;

  // Loop through the array to find min and max temperatures, ignoring 0 values
  for (int i = 0; i < 16; i++) {
    if (temperatures[i] != 0) {  // Ignore unavailable temperatures
      if (temperatures[i] < min_temp) {
        min_temp = temperatures[i];
      }
      if (temperatures[i] > max_temp) {
        max_temp = temperatures[i];
      }
    }
  }

  datalayer.battery.status.temperature_min_dC = min_temp;

  datalayer.battery.status.temperature_max_dC = max_temp;

  // Cold charge limit from settings, ishiev (2026-12-09)
  if (user_selected_rjxzs_cold_limit && max_temp != 0) {
    const int32_t min_temp_dC = static_cast<int16_t>(min_temp);
    uint32_t cold_limit_W = datalayer.battery.status.max_charge_power_W;
    if (min_temp_dC < user_selected_rjxzs_cold_stop_C * 10) {
      cold_limit_W = 0;
    } else if (min_temp_dC < user_selected_rjxzs_cold_t2_C * 10) {
      cold_limit_W = user_selected_rjxzs_cold_p2_W;
    } else if (min_temp_dC < user_selected_rjxzs_cold_t1_C * 10) {
      cold_limit_W = user_selected_rjxzs_cold_p1_W;
    }
    if (cold_limit_W < datalayer.battery.status.max_charge_power_W) {
      datalayer.battery.status.max_charge_power_W = cold_limit_W;
    }
  }

  // Charge limit by highest cell voltage, ishiev (2026-12-18)
  if (user_selected_rjxzs_cell_limit) {
    uint16_t highest_mV = 0;
    for (int i = 0; i < populated_cellvoltages && i < MAX_AMOUNT_CELLS; i++) {
      if (cellvoltages[i] > highest_mV) {
        highest_mV = cellvoltages[i];
      }
    }
    if (highest_mV >= user_selected_rjxzs_cell_stop_mV) {
      if (cell_limit_state != 2 && user_selected_rjxzs_cell_auto_soc) {
        write_soc(100);
      }
      cell_limit_state = 2;
    } else if (highest_mV >= user_selected_rjxzs_cell_v1_mV) {
      if (cell_limit_state == 0) {
        cell_limit_state = 1;
      }
    } else if (highest_mV > 0 && highest_mV < user_selected_rjxzs_cell_v1_mV - 50) {
      cell_limit_state = 0;  // 50 mV hysteresis
    } else if (cell_limit_state == 2) {
      cell_limit_state = 1;
    }
    uint32_t cell_limit_W = datalayer.battery.status.max_charge_power_W;
    if (cell_limit_state == 2) {
      cell_limit_W = 0;
    } else if (cell_limit_state == 1) {
      cell_limit_W = user_selected_rjxzs_cell_p1_W;
    }
    if (cell_limit_W < datalayer.battery.status.max_charge_power_W) {
      datalayer.battery.status.max_charge_power_W = cell_limit_W;
    }
  } else {
    cell_limit_state = 0;
  }

  //Map all cell voltages to the global array
  memcpy(datalayer.battery.status.cell_voltages_mV, cellvoltages, MAX_AMOUNT_CELLS * sizeof(uint16_t));

  datalayer.battery.info.number_of_cells = populated_cellvoltages;  // 1-192S

  //datalayer.battery.info.max_design_voltage_dV;  // TODO: Set according to cells?

  //datalayer.battery.info.min_design_voltage_dV;  // TODO: Set according to cells?

  datalayer.battery.status.cell_max_voltage_mV = maximum_cell_voltage;

  datalayer.battery.status.cell_min_voltage_mV = minimum_cell_voltage;
}

void RjxzsBms::handle_incoming_can_frame(CAN_frame rx_frame) {

  switch (rx_frame.ID) {
    case 0xF5:                 // This is the only message is sent from BMS
      setup_completed = true;  // Let the function know we no longer need to send startup messages
      datalayer.battery.status.CAN_battery_still_alive = CAN_STILL_ALIVE;
      mux = rx_frame.data.u8[0];

      if (mux == 0x01) {  // discharge protection voltage, protective current, battery pack capacity
        discharge_protection_voltage = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        protective_current = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        battery_pack_capacity = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x02) {  // Number of strings, charge protection voltage, protection temperature
        number_of_battery_strings = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        charging_protection_voltage = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        protection_temperature = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x03) {  // Total voltage/current/power
        total_voltage = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        total_current = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        total_power = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x04) {  // Capacity, percentages
        battery_usage_capacity = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        battery_capacity_percentage = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        charging_capacity = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x05) {  //Recovery / capacity
        charging_recovery_voltage = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        discharging_recovery_voltage = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        remaining_capacity = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x06) {  // temperature, equalization
        host_temperature = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        status_accounting = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        equalization_starting_voltage = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
        if ((status_accounting & 0x020) >> 5) {  //balancing active
          datalayer.battery.status.balancing_status = BALANCING_STATUS_ACTIVE;
          set_event_latched(EVENT_BALANCING_START, 0, battery_index);
        } else {  //balancing off
          datalayer.battery.status.balancing_status = BALANCING_STATUS_READY;
          set_event(EVENT_BALANCING_END, 0, battery_index);
        }
        if ((rx_frame.data.u8[4] & 0x40) >> 6) {
          charging_active = true;
          discharging_active = false;
        } else {
          charging_active = false;
          discharging_active = true;
        }
      } else if (mux >= 0x07 && mux <= 0x46) {
        // Cell voltages 1-192 (3 per message, 0x07=1-3, 0x08=4-6, ..., 0x46=190-192)
        int cell_index = (mux - 0x07) * 3;
        bool has_valid_data = false;
        for (int i = 0; i < 3; i++) {
          if (cell_index + i >= MAX_AMOUNT_CELLS) {
            break;
          }
          uint16_t cell_voltage = (rx_frame.data.u8[1 + i * 2] << 8) | rx_frame.data.u8[2 + i * 2];
          cellvoltages[cell_index + i] = cell_voltage;
          // Check if this cell has valid (non-zero) voltage data
          if (cell_voltage != 0) {
            has_valid_data = true;
          }
        }
        // Only update populated cell count if we received valid voltage data
        if (has_valid_data && cell_index + 2 >= populated_cellvoltages) {
          populated_cellvoltages = cell_index + 2 + 1;
        }
      } else if (mux == 0x47) {
        temperature_below_zero_mod1_4 = rx_frame.data.u8[2];
        module_1_temperature = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
      } else if (mux == 0x48) {
        module_2_temperature = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        module_3_temperature = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x49) {
        module_4_temperature = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
      } else if (mux == 0x4A) {
        temperature_below_zero_mod5_8 = rx_frame.data.u8[2];
        module_5_temperature = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
      } else if (mux == 0x4B) {
        module_6_temperature = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        module_7_temperature = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x4C) {
        module_8_temperature = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
      } else if (mux == 0x4D) {
        temperature_below_zero_mod9_12 = rx_frame.data.u8[2];
        module_9_temperature = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        module_10_temperature = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x4E) {
        module_11_temperature = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        module_12_temperature = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        module_13_temperature = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x4F) {
        module_14_temperature = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        module_15_temperature = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        module_16_temperature = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x50) {
        low_voltage_power_outage_protection = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        low_voltage_power_outage_delayed = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        num_of_triggering_protection_cells = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
      } else if (mux == 0x51) {
        balanced_reference_voltage = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        minimum_cell_voltage = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        maximum_cell_voltage = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
        charging_discharging_mos_status = rx_frame.data.u8[7];
        charging_discharging_mos_status_received = true;
      } else if (mux == 0x52) {
        accumulated_total_capacity_high = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        accumulated_total_capacity_low = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        pre_charge_delay_time = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
        LCD_status = rx_frame.data.u8[7];
      } else if (mux == 0x53) {
        differential_pressure_setting_value = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        use_capacity_to_automatically_reset = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        low_temperature_protection_setting_value = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
        protecting_historical_logs = rx_frame.data.u8[7];

        if ((protecting_historical_logs & 0x0F) > 0) {
          set_event(EVENT_RJXZS_LOG, 0, battery_index);
        } else {
          clear_event(EVENT_RJXZS_LOG, battery_index);
        }

        if (protecting_historical_logs == 0x01) {
          // Overcurrent protection
          set_event(EVENT_DISCHARGE_LIMIT_EXCEEDED, 0, battery_index);  // could also be EVENT_CHARGE_LIMIT_EXCEEDED
        } else if (protecting_historical_logs == 0x02) {
          // over discharge protection
          set_event(EVENT_BATTERY_UNDERVOLTAGE, 0, battery_index);
        } else if (protecting_historical_logs == 0x03) {
          // overcharge protection
          set_event(EVENT_BATTERY_OVERVOLTAGE, 0, battery_index);
        } else if (protecting_historical_logs == 0x04) {
          // Over temperature protection
          set_event(EVENT_BATTERY_OVERHEAT, 0, battery_index);
        } else if (protecting_historical_logs == 0x05) {
          // Battery string error protection
          set_event(EVENT_BATTERY_CAUTION, 0, battery_index);
        } else if (protecting_historical_logs == 0x06) {
          // Damaged charging relay
          set_event(EVENT_BATTERY_CHG_STOP_REQ, 0, battery_index);
        } else if (protecting_historical_logs == 0x07) {
          // Damaged discharge relay
          set_event(EVENT_BATTERY_DISCHG_STOP_REQ, 0, battery_index);
        } else if (protecting_historical_logs == 0x08) {
          // Low voltage power outage protection
          set_event(EVENT_12V_LOW, 0, battery_index);
        } else if (protecting_historical_logs == 0x09) {
          // Voltage difference protection
          set_event(EVENT_VOLTAGE_DIFFERENCE_BAT2, differential_pressure_setting_value);
        } else if (protecting_historical_logs == 0x0A) {
          // Low temperature protection
          set_event(EVENT_BATTERY_FROZEN, low_temperature_protection_setting_value, battery_index);
        }
      } else if (mux == 0x54) {
        hall_sensor_type = (rx_frame.data.u8[1] << 8) | rx_frame.data.u8[2];
        fan_start_setting_value = (rx_frame.data.u8[3] << 8) | rx_frame.data.u8[4];
        ptc_heating_start_setting_value = (rx_frame.data.u8[5] << 8) | rx_frame.data.u8[6];
        default_channel_state = rx_frame.data.u8[7];
      }
      break;
    default:
      break;
  }
}

void RjxzsBms::transmit_can(unsigned long currentMillis) {
  // Send 10s CAN Message
  if (currentMillis - previousMillis10s >= INTERVAL_10_S) {
    previousMillis10s = currentMillis;

    if (datalayer.system.status.system_status == FAULT) {
      // In case we lose BMS comms, resend CAN start
      setup_completed = false;
    }

    if (!setup_completed) {
      // 0x10 Communication connected flag: 0x0002 = connected
      memset(RJXZS_F4.data.u8, 0, 8);
      RJXZS_F4.data.u8[0] = 0x10;
      RJXZS_F4.data.u8[1] = 0x00;
      RJXZS_F4.data.u8[2] = 0x02;
      transmit_can_frame(&RJXZS_F4);

      // 0x1C CAN OK: 0x0002 = connected
      memset(RJXZS_F4.data.u8, 0, 8);
      RJXZS_F4.data.u8[0] = 0x1C;
      RJXZS_F4.data.u8[1] = 0x00;
      RJXZS_F4.data.u8[2] = 0x02;
      transmit_can_frame(&RJXZS_F4);
    }
  }
}

void RjxzsBms::send_rjxzs_command(uint8_t command, uint16_t value) {
  CAN_frame command_frame = {.FD = false, .ext_ID = true, .DLC = 3, .ID = 0xF4, .data = {0}};
  command_frame.data.u8[0] = command;
  command_frame.data.u8[1] = (value >> 8) & 0xFF;
  command_frame.data.u8[2] = value & 0xFF;
  transmit_can_frame(&command_frame);
}

void RjxzsBms::send_channel_control_command(uint16_t channel_state) {
  send_rjxzs_command(0x07, channel_state);
}

const char* RjxzsBms::rjxzs_charge_mos_status() {
  if (!charging_discharging_mos_status_received) {
    return "Unknown";
  }
  return (charging_discharging_mos_status & 0x10) ? "ON" : "OFF";
}

const char* RjxzsBms::rjxzs_discharge_mos_status() {
  if (!charging_discharging_mos_status_received) {
    return "Unknown";
  }
  return (charging_discharging_mos_status & 0x01) ? "ON" : "OFF";
}

const char* RjxzsBms::rjxzs_default_channel_state_status() {
  switch (default_channel_state) {
    case 0x01:
      return "ON after power-on";
    case 0x02:
      return "OFF after power-on";
    default:
      return "Unknown";
  }
}

const char* RjxzsBms::rjxzs_historical_log_status() {
  switch (protecting_historical_logs) {
    case 0x00:
      return "None";
    case 0x01:
      return "Overcurrent protection";
    case 0x02:
      return "Overdischarge protection";
    case 0x03:
      return "Overcharge protection";
    case 0x04:
      return "Over temperature protection";
    case 0x05:
      return "Battery string error protection";
    case 0x06:
      return "Damaged charging relay";
    case 0x07:
      return "Damaged discharge relay";
    case 0x08:
      return "Low voltage power outage protection";
    case 0x09:
      return "Voltage difference protection";
    case 0x0A:
      return "Low temperature protection";
    default:
      return "Unknown log code";
  }
}

void RjxzsBms::rjxzs_channel_on() {
  send_channel_control_command(0x01);
  logging.println("RJXZS Channel ON command sent");
}

void RjxzsBms::rjxzs_channel_off() {
  send_channel_control_command(0x02);
  logging.println("RJXZS Channel OFF command sent");
}

void RjxzsBms::rjxzs_clear_historical_logs() {
  send_rjxzs_command(0x13, 0x0001);
  logging.println("RJXZS Clear historical logs command sent");
}

// Writes used capacity (cmd 0x14) so the BMS shows the given SOC, ishiev (2026-12-18)
bool RjxzsBms::write_soc(int soc_pct) {
  if (battery_pack_capacity == 0 || soc_pct < 0 || soc_pct > 100) {
    logging.println("RJXZS Set SOC refused: pack capacity not read yet");
    return false;
  }
  // Refuse if used/pack capacity do not explain the reported SOC (unknown units)
  const int expected_pct = 100 - (battery_usage_capacity * 100) / battery_pack_capacity;
  if (abs(expected_pct - static_cast<int>(battery_capacity_percentage)) > 3) {
    logging.println("RJXZS Set SOC refused: capacity values inconsistent with SOC");
    return false;
  }
  const uint16_t used_capacity = (battery_pack_capacity * (100 - soc_pct)) / 100;
  send_rjxzs_command(0x14, used_capacity);
  logging.printf("RJXZS Set SOC %d pct: used capacity %d sent\n", soc_pct, used_capacity);
  return true;
}

bool RjxzsBms::rjxzs_set_soc(int soc_pct) {
  return write_soc(soc_pct);
}

// Writes pack capacity (cmd 0x03) in the units the BMS reports it, ishiev (2026-12-18)
bool RjxzsBms::rjxzs_set_capacity(int capacity_raw) {
  if (capacity_raw < 10 || capacity_raw > 60000) {
    return false;
  }
  send_rjxzs_command(0x03, capacity_raw);
  logging.printf("RJXZS Set capacity: %d sent\n", capacity_raw);
  return true;
}

// Used capacity auto reset (cmd 0x15): 1 on, 2 off, ishiev (2026-12-18)
bool RjxzsBms::rjxzs_set_auto_reset(bool enable) {
  send_rjxzs_command(0x15, enable ? 0x0001 : 0x0002);
  logging.printf("RJXZS Auto reset %s sent\n", enable ? "ON" : "OFF");
  return true;
}

static const char rjxzs_edit_script[] =
    "<script>function editRjxzs(n,t,min,max){var v=prompt(t+' ('+min+'-'+max+')');if(v!==null&&v!==''){"
    "if(v>=min&&v<=max){var x=new XMLHttpRequest();x.onload=function(){if(x.status==200){location.reload();}"
    "else{alert(x.responseText);}};x.open('GET','/updateRjxzs?'+n+'='+v,true);x.send();}"
    "else{alert('Invalid value. Please enter a value between '+min+' and '+max);}}}</script>";

const char* RjxzsBms::rjxzs_cell_limit_state() {
  if (!user_selected_rjxzs_cell_limit) {
    return "disabled";
  }
  switch (cell_limit_state) {
    case 1:
      return "reduced";
    case 2:
      return "stopped";
    default:
      return "normal";
  }
}

String RjxzsHtmlRenderer::get_status_html() {
  String content;
  content += "<h4>RJXZS BMS: Charge MOS: ";
  content += batt.rjxzs_charge_mos_status();
  content += " | Discharge MOS: ";
  content += batt.rjxzs_discharge_mos_status();
  content += " | Default channel: ";
  content += batt.rjxzs_default_channel_state_status();
  content += " | Log: ";
  content += batt.rjxzs_historical_log_status();
  content += "</h4><h4>Used capacity: ";
  content += String(batt.rjxzs_used_capacity());
  content += " | Pack capacity: ";
  content += String(batt.rjxzs_pack_capacity());
  content += " | Auto reset: ";
  content += String(batt.rjxzs_auto_reset());
  content += "</h4><h4><button onclick=\"editRjxzs('SOC','New BMS SOC in percent',0,100)\">Set RJXZS SOC</button> ";
  content += "<button onclick=\"editRjxzs('Capacity','New BMS pack capacity in 0.1 Ah',10,60000)\">Set RJXZS "
             "capacity</button> <button onclick=\"editRjxzs('AutoReset','BMS auto reset of used capacity: 1 = on, 2 = "
             "off',1,2)\">Set RJXZS auto reset</button></h4>";
  content += rjxzs_edit_script;
  content += "<h4>Cell voltage charge limit: ";
  content += batt.rjxzs_cell_limit_state();
  content += " | above ";
  content += String(user_selected_rjxzs_cell_v1_mV);
  content += " mV: ";
  content += String(user_selected_rjxzs_cell_p1_W);
  content += " W | stop above ";
  content += String(user_selected_rjxzs_cell_stop_mV);
  content += " mV | auto 100% SOC: ";
  content += user_selected_rjxzs_cell_auto_soc ? "on" : "off";
  content += "</h4>";
  return content;
}

void RjxzsBms::setup(void) {  // Performs one time setup at startup
  strncpy(datalayer.system.info.battery_protocol, Name, 63);
  datalayer.system.info.battery_protocol[63] = '\0';
  datalayer.battery.info.max_design_voltage_dV = user_selected_max_pack_voltage_dV;
  datalayer.battery.info.min_design_voltage_dV = user_selected_min_pack_voltage_dV;
  datalayer.battery.info.max_cell_voltage_mV = user_selected_max_cell_voltage_mV;
  datalayer.battery.info.min_cell_voltage_mV = user_selected_min_cell_voltage_mV;
  datalayer.system.status.battery_allows_contactor_closing = true;
}
