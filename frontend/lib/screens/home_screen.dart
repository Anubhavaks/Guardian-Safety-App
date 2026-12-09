import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolocator/geolocator.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../services/api_service.dart';
import 'contacts_screen.dart';
import 'login_screen.dart';
import 'package:shake/shake.dart';
import 'package:record/record.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter/foundation.dart';
import 'package:background_sms/background_sms.dart';
import 'package:permission_handler/permission_handler.dart';
import 'fake_call_screen.dart';
import 'heatmap_screen.dart';
import 'analytics_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  // --- CHECK-IN TIMER VARIABLES ---
  Timer? _checkInTimer;
  int _timeRemaining = 0;
  bool _isTimerActive = false;
  bool isEmergencyActive = false;
  int? currentAlertId;
  final TextEditingController pinController = TextEditingController();

  // --- LIVE TRACKING VARIABLES ---
  WebSocketChannel? _channel;
  StreamSubscription<Position>? _positionStream;
  final AudioRecorder _audioRecorder = AudioRecorder();
  ShakeDetector? _shakeDetector;

  @override
  void initState() {
    super.initState();

    // START THE SHAKE RADAR
    _shakeDetector = ShakeDetector.autoStart(
      onPhoneShake: (_) {
        if (!isEmergencyActive) {
          debugPrint("📱 SHAKE DETECTED! Triggering SOS...");
          _activateSOS();
        }
      },
      minimumShakeCount: 3,
      shakeThresholdGravity: 2.7,
    );
  }

  @override
  void dispose() {
    _shakeDetector?.stopListening();
    _checkInTimer?.cancel();
    _stopLiveTracking();
    pinController.dispose();
    super.dispose();
  }

  // --- START LIVE TRACKING ---
  void _startLiveTracking(int alertId) {
    // Matches ApiService.baseUrl (change to your laptop IPv4 for a physical phone)
    final wsHost = kIsWeb ? 'localhost:8000' : '10.0.2.2:8000';
    final wsUrl = Uri.parse('ws://$wsHost/ws/location/$alertId');
    _channel = WebSocketChannel.connect(wsUrl);

    const locationSettings = LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 5,
    );

    _positionStream = Geolocator.getPositionStream(locationSettings: locationSettings).listen(
      (Position position) {
        if (_channel != null) {
          final data = jsonEncode({
            'latitude': position.latitude,
            'longitude': position.longitude,
          });
          _channel!.sink.add(data);
        }
      },
    );
  }

  // --- STOP LIVE TRACKING ---
  void _stopLiveTracking() {
    _positionStream?.cancel();
    _positionStream = null;
    _channel?.sink.close();
    _channel = null;
  }

  Future<void> _captureAudioEvidence(int alertId) async {
    try {
      if (await _audioRecorder.hasPermission()) {
        String path = '';

        if (!kIsWeb) {
          final dir = await getTemporaryDirectory();
          path = '${dir.path}/evidence_$alertId.m4a';
        }

        await _audioRecorder.start(const RecordConfig(), path: path);
        debugPrint("🎙️ RECORDING EVIDENCE FOR 10 SECONDS...");

        await Future.delayed(const Duration(seconds: 10));

        final String? finalPath = await _audioRecorder.stop();
        debugPrint("🛑 Recording stopped. File saved at: $finalPath");

        if (finalPath != null) {
          bool success = await ApiService.uploadAudio(alertId, finalPath);
          if (success) {
            debugPrint("✅ AUDIO EVIDENCE SUCCESSFULLY UPLOADED TO BACKEND!");
          }
        }
      }
    } catch (e) {
      debugPrint("Microphone error: $e");
    }
  }

  Future<void> _activateSOS() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString('token');

    if (token == null) return;

    double? lat;
    double? lng;

    try {
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }

      if (permission == LocationPermission.whileInUse || permission == LocationPermission.always) {
        Position position = await Geolocator.getCurrentPosition(desiredAccuracy: LocationAccuracy.high);
        lat = position.latitude;
        lng = position.longitude;
      }
    } catch (e) {
      debugPrint("Location error: $e");
    }

    // --- THE OFFLINE TRAP (SINGLE CALL) ---
    try {
      final alertData = await ApiService.triggerSos(token, lat: lat, lng: lng);

      if (alertData != null) {
        setState(() {
          isEmergencyActive = true;
          currentAlertId = alertData['id'];
        });

        _startLiveTracking(currentAlertId!);
        _captureAudioEvidence(currentAlertId!);
      } else {
        // ApiService returns null on network failure -> trigger Offline SMS Fallback
        setState(() {
          isEmergencyActive = true;
        });
        await _sendOfflineSMS(lat, lng);
      }
    } catch (e) {
      debugPrint("API FAILED: $e");
      setState(() {
        isEmergencyActive = true;
      });
      await _sendOfflineSMS(lat, lng);
    }
  }

  // --- OFFLINE SMS FALLBACK ENGINE ---
  Future<void> _sendOfflineSMS(double? lat, double? lng) async {
    debugPrint("📡 NO INTERNET DETECTED! INITIATING OFFLINE SMS FALLBACK...");

    var status = await Permission.sms.status;
    if (!status.isGranted) {
      status = await Permission.sms.request();
    }

    if (status.isGranted) {
      String locationLink = (lat != null && lng != null)
          ? "http://maps.google.com/?q=$lat,$lng"
          : "Location unavailable";

      String message = "🚨 URGENT: I am in danger and have no internet! My last known location is: $locationLink";

      final prefs = await SharedPreferences.getInstance();
      final String? contactsJson = prefs.getString('emergency_contacts_cache');

      if (contactsJson != null) {
        final List<dynamic> decoded = jsonDecode(contactsJson);

        for (var contact in decoded) {
          String phone = contact['contact_phone'];

          SmsStatus result = await BackgroundSms.sendMessage(
            phoneNumber: phone,
            message: message,
          );

          if (result == SmsStatus.sent) {
            debugPrint("✅ OFFLINE SMS SENT TO: $phone");
          } else {
            debugPrint("❌ FAILED TO SEND OFFLINE SMS TO: $phone");
          }
        }

        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Offline SOS Dispatched via Native SMS!"),
            backgroundColor: Colors.orange,
          ),
        );
      } else {
        debugPrint("⚠️ No offline contacts cached!");
      }
    } else {
      debugPrint("❌ SMS Permission Denied!");
    }
  }


  // --- I AM SAFE (CANCEL TIMER) ---
  void _cancelSafetyTimer() {
    _checkInTimer?.cancel();
    setState(() {
      _isTimerActive = false;
      _timeRemaining = 0;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text("Check-in successful. Stay safe!"), backgroundColor: Colors.green),
    );
  }

  Future<void> _cancelSOS() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString('token');
    final pin = pinController.text;

    if (token != null && currentAlertId != null) {
      final success = await ApiService.cancelSos(currentAlertId!, pin, token);
      if (success) {
        _stopLiveTracking();

        setState(() {
          isEmergencyActive = false;
          currentAlertId = null;
          pinController.clear();
        });
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Alert Cancelled Successfully", style: TextStyle(color: Colors.green))),
        );
      } else {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Invalid PIN. Cannot cancel alert.", style: TextStyle(color: Colors.red))),
        );
      }
    }
  }

  Future<void> _logout() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('token');

    if (!mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (context) => const LoginScreen()),
    );
  }

  // --- SECURE DISMANTLE DIALOG ---
  void _showDismantleDialog() {
    pinController.clear();

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        backgroundColor: const Color(0xFF1A1A2E),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(color: Colors.redAccent, width: 1),
        ),
        title: const Text(
          "SECURE DISMANTLE",
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
        ),
        content: TextField(
          controller: pinController,
          keyboardType: TextInputType.number,
          obscureText: true,
          style: const TextStyle(color: Colors.white, fontSize: 24, letterSpacing: 8.0),
          textAlign: TextAlign.center,
          decoration: const InputDecoration(
            hintText: "****",
            hintStyle: TextStyle(color: Colors.white30),
            enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.grey)),
            focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.redAccent)),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("CANCEL", style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () {
              Navigator.pop(context);
              _cancelSOS();
            },
            child: const Text("CONFIRM", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  // --- TIMER SETUP DIALOG ---
  // --- START THE DEAD MAN'S SWITCH (NOW TAKES SECONDS) ---
  void _startSafetyTimer(int totalSeconds) {
    setState(() {
      _timeRemaining = totalSeconds;
      _isTimerActive = true;
    });

    _checkInTimer?.cancel();
    _checkInTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_timeRemaining > 1) {
        setState(() {
          _timeRemaining--;
        });
      } else {
        timer.cancel();
        setState(() {
          _timeRemaining = 0;
          _isTimerActive = false;
        });
        debugPrint("⏰ TIMER EXPIRED! AUTO-TRIGGERING SOS...");
        _activateSOS();
      }
    });
  }

  // --- TIMER SETUP DIALOG ---
  void _showTimerSetupDialog() {
    final TextEditingController minutesController = TextEditingController(text: "1");

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: const Color(0xFF1A1A2E),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(color: Colors.orangeAccent, width: 1),
        ),
        title: const Text(
          "SET JOURNEY TIMER",
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
          textAlign: TextAlign.center,
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              "How many minutes until you reach your destination?",
              style: TextStyle(color: Colors.grey, fontSize: 14),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            TextField(
              controller: minutesController,
              keyboardType: TextInputType.number,
              style: const TextStyle(color: Colors.white, fontSize: 32, fontWeight: FontWeight.bold),
              textAlign: TextAlign.center,
              decoration: const InputDecoration(
                suffixText: " min",
                suffixStyle: TextStyle(color: Colors.grey, fontSize: 16),
                enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.grey)),
                focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.orangeAccent)),
              ),
            ),
            const SizedBox(height: 15),
            TextButton(
              onPressed: () {
                Navigator.pop(context);
                _startSafetyTimer(10); // 10-second quick test for demos
              },
              child: const Text(
                "⚡ QUICK 10-SEC DEMO",
                style: TextStyle(color: Color(0xFF66FCF1), fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("CANCEL", style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.orangeAccent),
            onPressed: () {
              int? customMinutes = int.tryParse(minutesController.text);
              if (customMinutes != null && customMinutes > 0) {
                Navigator.pop(context);
                _startSafetyTimer(customMinutes * 60);
              } else {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text("Please enter a valid number of minutes."),
                    backgroundColor: Colors.red,
                  ),
                );
              }
            },
            child: const Text("START", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }
  // --- TRIGGER THE FAKE CALL ---
  void _scheduleFakeCall() {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text("Incoming call in 10 seconds..."),
        backgroundColor: Colors.blueGrey,
      ),
    );

    Future.delayed(const Duration(seconds: 10), () {
      if (mounted && !isEmergencyActive) {
        Navigator.push(
          context,
          MaterialPageRoute(builder: (context) => const FakeCallScreen(callerName: "Dad")),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0B0C10),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Row(
          children: [
            Icon(Icons.shield_moon, color: Color(0xFF66FCF1), size: 28),
            SizedBox(width: 10),
            Text(
              "GuardianAI",
              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 24, letterSpacing: 1.2),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.logout, color: Colors.white70),
            onPressed: _logout,
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 10.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // --- 1. LIVE SYSTEM STATUS CARD ---
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: const Color(0xFF1F2833).withOpacity(0.5),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: Colors.white.withOpacity(0.05), width: 1),
                ),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text("System Status", style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                        _buildStatusIndicator(),
                      ],
                    ),
                    if (_isTimerActive) ...[
                      const Divider(color: Colors.white10, height: 30),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.timer_outlined, color: Color(0xFF66FCF1), size: 18),
                              const SizedBox(width: 8),
                              Text(
                                _formatDuration(_timeRemaining),
                                style: const TextStyle(
                                  color: Color(0xFF66FCF1),
                                  fontWeight: FontWeight.bold,
                                  fontSize: 18,
                                  fontFamily: 'monospace',
                                ),
                              ),
                            ],
                          ),
                          TextButton.icon(
                            onPressed: _cancelSafetyTimer,
                            icon: const Icon(Icons.check_circle, color: Color(0xFF4CD964), size: 18),
                            label: const Text(
                              "I'M SAFE",
                              style: TextStyle(color: Color(0xFF4CD964), fontWeight: FontWeight.bold),
                            ),
                          )
                        ],
                      ),
                    ],
                  ],
                ),
              ),

              const SizedBox(height: 50),

              // --- 2. THE HERO SOS BUTTON ---
              GestureDetector(
                onTap: () {
                  if (!isEmergencyActive) {
                    _activateSOS();
                  } else {
                    _showDismantleDialog();
                  }
                },
                child: Container(
                  width: 220,
                  height: 220,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: isEmergencyActive ? Colors.transparent : const Color(0xFFFF3B30),
                    border: isEmergencyActive ? Border.all(color: const Color(0xFFFF3B30), width: 4) : null,
                    boxShadow: isEmergencyActive
                        ? []
                        : [
                            BoxShadow(
                              color: const Color(0xFFFF3B30).withOpacity(0.6),
                              blurRadius: 60,
                              spreadRadius: 15,
                            )
                          ],
                  ),
                  child: Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          isEmergencyActive ? Icons.lock_outline : Icons.power_settings_new,
                          color: isEmergencyActive ? const Color(0xFFFF3B30) : Colors.white,
                          size: 60,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          isEmergencyActive ? "DISARM" : "SOS",
                          style: TextStyle(
                            color: isEmergencyActive ? const Color(0xFFFF3B30) : Colors.white,
                            fontSize: 32,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 2.0,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

              const SizedBox(height: 60),

              // --- 3. ENTERPRISE FEATURE GRID ---
              Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      _buildFeatureCard(
                        title: "Heatmap",
                        icon: Icons.map_outlined,
                        color: const Color(0xFF66FCF1),
                        onTap: () {
                          Navigator.push(context, MaterialPageRoute(builder: (context) => const HeatmapScreen()));
                        },
                      ),
                      _buildFeatureCard(
                        title: "Fake Call",
                        icon: Icons.phone_in_talk,
                        color: const Color(0xFF9D4EDD),
                        onTap: () {
                          if (!isEmergencyActive) _scheduleFakeCall();
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      _buildFeatureCard(
                        title: "Contacts",
                        icon: Icons.shield_outlined,
                        color: const Color(0xFFFF9500),
                        onTap: () {
                          Navigator.push(context, MaterialPageRoute(builder: (context) => const ContactsScreen()));
                        },
                      ),
                      _buildFeatureCard(
                        title: "Timer",
                        icon: Icons.timer,
                        color: const Color(0xFFC5C6C7),
                        onTap: _showTimerSetupDialog,
                      ),
                    ],
                  ),
                ],
              ),

              const SizedBox(height: 30),

              // --- 4. SYSTEM ANALYTICS BUTTON ---
              GestureDetector(
                onTap: () {
                  Navigator.push(context, MaterialPageRoute(builder: (context) => const AnalyticsScreen()));
                },
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  decoration: BoxDecoration(
                    color: const Color(0xFF1F2833).withOpacity(0.4),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFF66FCF1).withOpacity(0.3), width: 1),
                  ),
                  child: const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.analytics_outlined, color: Color(0xFF66FCF1)),
                      SizedBox(width: 10),
                      Text(
                        "SYSTEM ANALYTICS & ARCHITECTURE",
                        style: TextStyle(
                          color: Color(0xFF66FCF1),
                          fontWeight: FontWeight.bold,
                          letterSpacing: 1.0,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 40),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFeatureCard({
    required String title,
    required IconData icon,
    required Color color,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: MediaQuery.of(context).size.width * 0.42,
        padding: const EdgeInsets.symmetric(vertical: 25, horizontal: 15),
        decoration: BoxDecoration(
          color: const Color(0xFF1F2833).withOpacity(0.4),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white.withOpacity(0.05), width: 1),
        ),
        child: Column(
          children: [
            Icon(icon, color: color, size: 36),
            const SizedBox(height: 15),
            Text(
              title,
              style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    );
  }

  String _formatDuration(int totalSeconds) {
    int minutes = totalSeconds ~/ 60;
    int seconds = totalSeconds % 60;
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }

  Widget _buildStatusIndicator() {
    return Row(
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: isEmergencyActive ? const Color(0xFFFF3B30) : const Color(0xFF66FCF1),
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: isEmergencyActive ? const Color(0xFFFF3B30) : const Color(0xFF66FCF1),
                blurRadius: 10,
              )
            ],
          ),
        ),
        const SizedBox(width: 8),
        Text(
          isEmergencyActive ? "EMERGENCY ACTIVE" : "ARMED & READY",
          style: TextStyle(
            color: isEmergencyActive ? const Color(0xFFFF3B30) : const Color(0xFF66FCF1),
            fontWeight: FontWeight.w800,
            fontSize: 12,
            letterSpacing: 1.5,
          ),
        ),
      ],
    );
  }
}