#include <WiFi.h>
#include <WebServer.h>
#include <Adafruit_NeoPixel.h>

// MVP 設定：改成你的 Wi-Fi 與燈珠腳位。
const char* WIFI_SSID = "YOUR_WIFI_NAME";
const char* WIFI_PASSWORD = "YOUR_WIFI_PASSWORD";
constexpr int LED_PIN = 8;
constexpr int LED_COUNT = 1;

WebServer server(80);
Adafruit_NeoPixel pixels(LED_COUNT, LED_PIN, NEO_GRB + NEO_KHZ800);

void setColor(uint8_t red, uint8_t green, uint8_t blue) {
  pixels.setPixelColor(0, pixels.Color(red, green, blue));
  pixels.show();
}

void applyState(const String& body) {
  if (body.indexOf("\"aggregate\" : \"error\"") >= 0 ||
      body.indexOf("\"aggregate\":\"error\"") >= 0) {
    setColor(255, 0, 0);
  } else if (body.indexOf("needs_attention") >= 0) {
    setColor(255, 120, 0);
  } else if (body.indexOf("generating") >= 0) {
    setColor(0, 80, 255);
  } else if (body.indexOf("completed") >= 0) {
    setColor(0, 255, 80);
  } else if (body.indexOf("inaccessible") >= 0) {
    setColor(170, 0, 255);
  } else if (body.indexOf("idle") >= 0) {
    setColor(110, 110, 110);
  } else {
    setColor(0, 0, 0);
  }
}

void setup() {
  Serial.begin(115200);
  pixels.begin();
  setColor(30, 0, 30);

  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  while (WiFi.status() != WL_CONNECTED) {
    delay(400);
  }

  Serial.print("ESP32 URL: http://");
  Serial.print(WiFi.localIP());
  Serial.println("/state");

  server.on("/state", HTTP_POST, []() {
    const String body = server.arg("plain");
    applyState(body);
    server.send(200, "application/json", "{\"ok\":true}");
  });

  server.on("/", HTTP_GET, []() {
    server.send(200, "text/plain", "AI Status Light ESP32 is ready");
  });

  server.begin();
  setColor(110, 110, 110);
}

void loop() {
  server.handleClient();
}
