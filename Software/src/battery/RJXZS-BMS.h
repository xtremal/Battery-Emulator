#ifndef RJXZS_BMS_H
#define RJXZS_BMS_H

#include "../system_settings.h"
#include "CanBattery.h"

class RjxzsBms;

class RjxzsHtmlRenderer : public BatteryHtmlRenderer {
 public:
  RjxzsHtmlRenderer(RjxzsBms& b) : batt(b) {}
  bool renders_own_battery_data() { return true; }
  String get_status_html();

 private:
  RjxzsBms& batt;
};

class RjxzsBms : public CanBattery {
 public:
  bool mandatory_charge_taper() { return true; }
  RjxzsBms() : CanBattery(CAN_Speed::CAN_SPEED_250KBPS), renderer(*this) {}

  virtual void setup(void);
  virtual void handle_incoming_can_frame(CAN_frame rx_frame);
  virtual void update_values();
  virtual void transmit_can(unsigned long currentMillis);
  bool supports_rjxzs_channel_control() { return true; }
  const char* rjxzs_charge_mos_status();
  const char* rjxzs_discharge_mos_status();
  const char* rjxzs_default_channel_state_status();
  const char* rjxzs_historical_log_status();
  void rjxzs_channel_on();
  void rjxzs_channel_off();
  void rjxzs_clear_historical_logs();
  bool rjxzs_set_soc(int soc_pct);
  bool rjxzs_set_capacity(int capacity_raw);
  bool rjxzs_set_auto_reset(bool enable);
  const char* rjxzs_cell_limit_state();
  uint16_t rjxzs_used_capacity() { return battery_usage_capacity; }
  uint16_t rjxzs_pack_capacity() { return battery_pack_capacity; }
  uint16_t rjxzs_auto_reset() { return use_capacity_to_automatically_reset; }
  BatteryHtmlRenderer& get_status_renderer() { return renderer; }
  static constexpr const char* Name = "RJXZS BMS, DIY battery";

 private:
  RjxzsHtmlRenderer renderer;
  static const int MAX_CHARGE_POWER_WHEN_TOPBALANCING_W = 500;

  unsigned long previousMillis10s = 0;  // will store last time a 10s CAN Message was sent

  //Actual content messages
  CAN_frame RJXZS_F4 = {.FD = false, .ext_ID = true, .DLC = 3, .ID = 0xF4, .data = {0x1C, 0x00, 0x02}};

  void send_rjxzs_command(uint8_t command, uint16_t value);
  void send_channel_control_command(uint16_t channel_state);
  bool write_soc(int soc_pct);
  uint8_t cell_limit_state = 0;  // 0 normal, 1 reduced, 2 stopped

  static const int FIVE_MINUTES = 60;

  uint8_t mux = 0;
  bool setup_completed = false;
  uint16_t total_voltage = 3700;
  int16_t total_current = 0;
  uint16_t total_power = 0;
  uint16_t battery_usage_capacity = 0;
  uint16_t battery_capacity_percentage = 0;
  uint16_t charging_capacity = 0;
  uint16_t charging_recovery_voltage = 0;
  uint16_t discharging_recovery_voltage = 0;
  uint16_t remaining_capacity = 0;
  int16_t host_temperature = 0;
  uint16_t status_accounting = 0;
  uint16_t equalization_starting_voltage = 0;
  uint16_t discharge_protection_voltage = 0;
  uint16_t protective_current = 0;
  uint16_t battery_pack_capacity = 0;
  uint16_t number_of_battery_strings = 0;
  uint16_t charging_protection_voltage = 0;
  int16_t protection_temperature = 0;
  bool temperature_below_zero_mod1_4 = false;
  bool temperature_below_zero_mod5_8 = false;
  bool temperature_below_zero_mod9_12 = false;
  bool temperature_below_zero_mod13_16 = false;
  uint16_t module_1_temperature = 0;
  uint16_t module_2_temperature = 0;
  uint16_t module_3_temperature = 0;
  uint16_t module_4_temperature = 0;
  uint16_t module_5_temperature = 0;
  uint16_t module_6_temperature = 0;
  uint16_t module_7_temperature = 0;
  uint16_t module_8_temperature = 0;
  uint16_t module_9_temperature = 0;
  uint16_t module_10_temperature = 0;
  uint16_t module_11_temperature = 0;
  uint16_t module_12_temperature = 0;
  uint16_t module_13_temperature = 0;
  uint16_t module_14_temperature = 0;
  uint16_t module_15_temperature = 0;
  uint16_t module_16_temperature = 0;
  uint16_t low_voltage_power_outage_protection = 0;
  uint16_t low_voltage_power_outage_delayed = 0;
  uint16_t num_of_triggering_protection_cells = 0;
  uint16_t balanced_reference_voltage = 0;
  uint16_t minimum_cell_voltage = 3300;
  uint16_t maximum_cell_voltage = 3300;
  uint8_t charging_discharging_mos_status = 0;
  bool charging_discharging_mos_status_received = false;
  uint16_t cellvoltages[MAX_AMOUNT_CELLS] = {0};
  uint8_t populated_cellvoltages = 0;
  uint16_t accumulated_total_capacity_high = 0;
  uint16_t accumulated_total_capacity_low = 0;
  uint16_t pre_charge_delay_time = 0;
  uint16_t LCD_status = 0;
  uint16_t differential_pressure_setting_value = 0;
  uint16_t use_capacity_to_automatically_reset = 0;
  uint16_t low_temperature_protection_setting_value = 0;
  uint16_t protecting_historical_logs = 0;
  uint16_t hall_sensor_type = 0;
  uint16_t fan_start_setting_value = 0;
  uint16_t ptc_heating_start_setting_value = 0;
  uint16_t default_channel_state = 0;
  uint8_t timespent_without_soc = 0;
  bool charging_active = false;
  bool discharging_active = false;
};

#endif
