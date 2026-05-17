import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';
import 'package:camera/camera.dart';
import 'package:provider/provider.dart';
import 'package:http/http.dart' as http;
import 'dart:convert';
import 'dart:async';
import 'dart:math' as math;
import 'location_service.dart';
import 'core/rule_engine.dart';
import 'core/ml_service.dart';
import 'ui/face_camera.dart';
import 'ui/alarm_overlay.dart';
import 'ui/setup_screen.dart';
import 'providers/drowsiness_provider.dart';
import 'core/audio_service.dart';

List<CameraDescription> globalCameras = [];

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  try {
    globalCameras = await availableCameras();
  } catch (e) {
    debugPrint('Camera error: $e');
  }

  runApp(
    ChangeNotifierProvider(
      create: (_) => DrowsinessProvider(),
      child: const DrivingAssistantApp(),
    ),
  );
}

class DrivingAssistantApp extends StatelessWidget {
  const DrivingAssistantApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.light(useMaterial3: true).copyWith(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blueAccent),
      ),
      darkTheme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: Colors.black,
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blueAccent, brightness: Brightness.dark),
      ),
      themeMode: ThemeMode.system,
      home: const SetupScreen(),
    );
  }
}

class DashboardScreen extends StatefulWidget {
  final LatLng? startPoint;
  final LatLng? endPoint;

  const DashboardScreen({super.key, this.startPoint, this.endPoint});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  final MapController _mapController = MapController();
  final LocationService _locationService = LocationService();
  final RuleEngine _ruleEngine = RuleEngine();
  final AudioService _audioService = AudioService();
  late final MLService _mlService;

  LatLng _currentPosition = const LatLng(33.6844, 73.0479); // Default to Islamabad
  double _currentHeading = 0.0;
  int _currentSpeed = 0;
  bool _isPermissionGranted = false;
  List<LatLng> _routePoints = [];
  double _totalOriginalDistance = 0;
  double _totalOriginalDurationSeconds = 0;

  String _distanceRemainingText = "-- km";
  String _timeRemainingText = "-- min";

  Color _statusColor = Colors.greenAccent;
  String _statusText = "SYSTEM ACTIVE: SAFE";

  bool _isDarkMode = true;
  bool _isSimulating = false;
  bool _isFollowMode = true; // Auto-center map on car
  int _simulationIndex = 0;
  int _speedMultiplier = 1;
  Timer? _simulationTimer;

  @override
  void initState() {
    super.initState();
    _mlService = MLService();
    _mlService.initialize();
    
    if (widget.startPoint != null) {
      _currentPosition = widget.startPoint!;
    }

    _mlService.eyeDataStream.listen((eyeData) {
      if (eyeData.hasValidData) {
        context.read<DrowsinessProvider>().updateEyeOpenness(
          eyeData.leftEyeOpenProbability!,
          eyeData.rightEyeOpenProbability!,
        );
      }
    });
    
    _initializeTracking();
    if (widget.startPoint != null && widget.endPoint != null) {
      _fetchRoute(widget.startPoint!, widget.endPoint!);
    }
  }

  Future<void> _fetchRoute(LatLng start, LatLng end) async {
    final url = Uri.parse(
        'https://router.project-osrm.org/route/v1/driving/${start.longitude},${start.latitude};${end.longitude},${end.latitude}?overview=full&geometries=polyline');

    try {
      final response = await http.get(url);
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['routes'] != null && data['routes'].isNotEmpty) {
          final route = data['routes'][0];
          final geometry = route['geometry'];
          _totalOriginalDistance = (route['distance'] as num).toDouble();
          _totalOriginalDurationSeconds = (route['duration'] as num).toDouble();

          setState(() {
            _routePoints = _decodePolyline(geometry);
            _updateRouteLabels();
          });
          
          if (_routePoints.isNotEmpty) {
            final bounds = LatLngBounds.fromPoints(_routePoints);
            _mapController.fitCamera(CameraFit.bounds(bounds: bounds, padding: const EdgeInsets.all(70)));
          }
        }
      }
    } catch (e) {
      debugPrint('Error fetching route: $e');
    }
  }

  void _updateRouteLabels() {
    if (_routePoints.isEmpty) return;
    
    double remainingRatio = (_routePoints.length - _simulationIndex) / _routePoints.length;
    if (remainingRatio < 0) remainingRatio = 0;

    double remainingDistanceKm = (_totalOriginalDistance * remainingRatio) / 1000.0;
    
    // Time adjustment: divide by multiplier during simulation to reflect faster travel
    double adjustedDurationSeconds = (_totalOriginalDurationSeconds * remainingRatio) / _speedMultiplier;
    double adjustedMinutes = adjustedDurationSeconds / 60.0;

    setState(() {
      _distanceRemainingText = "${remainingDistanceKm.toStringAsFixed(1)} km";
      _timeRemainingText = "${adjustedMinutes.round()} min";
    });
  }

  List<LatLng> _decodePolyline(String str) {
    List<LatLng> polyline = [];
    int index = 0, len = str.length;
    int lat = 0, lng = 0;

    while (index < len) {
      int b, shift = 0, result = 0;
      do {
        b = str.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      int dlat = ((result & 1) != 0 ? ~(result >> 1) : (result >> 1));
      lat += dlat;

      shift = 0;
      result = 0;
      do {
        b = str.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      int dlng = ((result & 1) != 0 ? ~(result >> 1) : (result >> 1));
      lng += dlng;

      polyline.add(LatLng(lat / 1E5, lng / 1E5));
    }
    return polyline;
  }

  Future<void> _initializeTracking() async {
    bool granted = await _locationService.requestLocationPermission();
    setState(() {
      _isPermissionGranted = granted;
    });

    if (granted && !_isSimulating) {
      _locationService.getLiveLocationStream().listen((Position position) {
        if (mounted && !_isSimulating) {
          setState(() {
            _currentHeading = position.heading;
            _currentPosition = LatLng(position.latitude, position.longitude);
            _currentSpeed = (position.speed * 3.6).round();
          });

          _ruleEngine.updateAreaSpeedLimit(_currentPosition.latitude, _currentPosition.longitude);
          bool shouldWarn = _ruleEngine.analyzeSpeed(_currentSpeed, (newColor, newText) {
            if (mounted) {
              setState(() {
                _statusColor = newColor;
                _statusText = newText;
              });
            }
          });

          if (shouldWarn) {
            _audioService.playWarningOnce();
          }

          if (_isFollowMode) {
            _mapController.move(_currentPosition, _mapController.camera.zoom);
          }
        }
      });
    }
  }

  void _recenterToCurrentLocation() async {
    setState(() {
      _isFollowMode = true;
    });
    try {
      Position position = await Geolocator.getCurrentPosition();
      LatLng current = LatLng(position.latitude, position.longitude);
      _mapController.move(current, 16.0);
      setState(() {
        _currentPosition = current;
        _currentHeading = position.heading;
      });
    } catch (e) {
      debugPrint("Error recentering: $e");
    }
  }

  void _startSimulation() {
    if (_routePoints.isEmpty) return;
    
    _simulationTimer?.cancel();
    setState(() {
      _isSimulating = true;
      _simulationIndex = 0;
    });

    _runSimulationLoop();
  }

  void _runSimulationLoop() {
    _simulationTimer?.cancel();
    _simulationTimer = Timer.periodic(
      Duration(milliseconds: (800 / _speedMultiplier).round()),
      (timer) {
        if (_simulationIndex < _routePoints.length) {
          LatLng nextPos = _routePoints[_simulationIndex];
          
          double heading = 0;
          if (_simulationIndex > 0) {
            heading = _calculateBearing(_routePoints[_simulationIndex - 1], nextPos);
          }

          setState(() {
            _currentHeading = heading;
            _currentPosition = nextPos;
            // Simulated speed increases with multiplier
            _currentSpeed = (40 + (10 * _speedMultiplier)).round();
            _simulationIndex++;
            _updateRouteLabels();
          });
          
          _ruleEngine.updateAreaSpeedLimit(_currentPosition.latitude, _currentPosition.longitude);
          bool shouldWarn = _ruleEngine.analyzeSpeed(_currentSpeed, (newColor, newText) {
            if (mounted) {
              setState(() {
                _statusColor = newColor;
                _statusText = newText;
              });
            }
          });

          if (shouldWarn) {
            _audioService.playWarningOnce();
          }

          if (_isFollowMode) {
            _mapController.move(_currentPosition, _mapController.camera.zoom);
          }
        } else {
          _stopSimulation();
        }
      },
    );
  }

  double _calculateBearing(LatLng start, LatLng end) {
    double lat1 = start.latitude * math.pi / 180;
    double lon1 = start.longitude * math.pi / 180;
    double lat2 = end.latitude * math.pi / 180;
    double lon2 = end.longitude * math.pi / 180;

    double dLon = lon2 - lon1;
    double y = math.sin(dLon) * math.cos(lat2);
    double x = math.cos(lat1) * math.sin(lat2) - math.sin(lat1) * math.cos(lat2) * math.cos(dLon);
    double brng = math.atan2(y, x);
    return (brng * 180 / math.pi + 360) % 360;
  }

  void _stopSimulation() {
    _simulationTimer?.cancel();
    setState(() {
      _isSimulating = false;
      _currentSpeed = 0;
    });
  }

  @override
  void dispose() {
    _mlService.dispose();
    _simulationTimer?.cancel();
    _audioService.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_isPermissionGranted) {
      return const Scaffold(
        body: Center(child: Text("Please grant location permissions.")),
      );
    }

    return Consumer<DrowsinessProvider>(
      builder: (context, drowsinessProvider, child) {
        return Scaffold(
          body: Stack(
            children: [
              FlutterMap(
                mapController: _mapController,
                options: MapOptions(
                  initialCenter: _currentPosition,
                  initialZoom: 14.0,
                  onPositionChanged: (pos, hasGesture) {
                    if (hasGesture && _isFollowMode) {
                      setState(() {
                        _isFollowMode = false;
                      });
                    }
                  },
                ),
                children: [
                  TileLayer(
                    urlTemplate: _isDarkMode 
                      ? 'https://{s}.basemaps.cartocdn.com/dark_all/{z}/{x}/{y}{r}.png'
                      : 'https://{s}.basemaps.cartocdn.com/rastertiles/voyager/{z}/{x}/{y}{r}.png',
                    subdomains: const ['a', 'b', 'c', 'd'],
                    userAgentPackageName: 'com.example.ai_driving_assistant',
                  ),
                  if (_routePoints.isNotEmpty)
                    PolylineLayer(
                      polylines: [
                        Polyline(
                          // Remove covered parts by starting from _simulationIndex
                          points: _routePoints.sublist(_simulationIndex),
                          color: Colors.blueAccent.withOpacity(0.8),
                          strokeWidth: 6,
                        ),
                      ],
                    ),
                  MarkerLayer(
                    markers: [
                      // Google Maps Style Navigation Arrow
                      Marker(
                        point: _currentPosition,
                        width: 55,
                        height: 55,
                        child: Transform.rotate(
                          angle: (_currentHeading) * math.pi / 180,
                          child: Icon(
                            Icons.navigation, 
                            color: _isDarkMode ? Colors.blueAccent : Colors.blue, 
                            size: 45,
                            shadows: const [Shadow(color: Colors.black45, blurRadius: 10)],
                          ),
                        ),
                      ),
                      if (widget.endPoint != null)
                        Marker(
                          point: widget.endPoint!,
                          width: 45,
                          height: 45,
                          child: const Icon(Icons.location_on, color: Colors.redAccent, size: 40),
                        ),
                    ],
                  ),
                ],
              ),

              // Back Button
              Positioned(
                top: MediaQuery.of(context).padding.top + 10,
                left: 16,
                child: CircleAvatar(
                  backgroundColor: _isDarkMode ? Colors.black54 : Colors.white70,
                  child: IconButton(
                    icon: Icon(Icons.arrow_back, color: _isDarkMode ? Colors.white : Colors.black87),
                    onPressed: () {
                      _stopSimulation();
                      Navigator.pushReplacement(
                        context,
                        MaterialPageRoute(builder: (context) => const SetupScreen()),
                      );
                    },
                  ),
                ),
              ),

              // Theme Toggle
              Positioned(
                top: MediaQuery.of(context).padding.top + 10,
                right: 16,
                child: CircleAvatar(
                  backgroundColor: _isDarkMode ? Colors.black54 : Colors.white70,
                  child: IconButton(
                    icon: Icon(_isDarkMode ? Icons.light_mode : Icons.dark_mode, color: _isDarkMode ? Colors.white : Colors.black87),
                    onPressed: () => setState(() => _isDarkMode = !_isDarkMode),
                  ),
                ),
              ),

              // Recenter Button
              Positioned(
                bottom: 220,
                right: 16,
                child: FloatingActionButton(
                  mini: true,
                  heroTag: 'recenter',
                  backgroundColor: _isDarkMode ? Colors.blueAccent : Colors.white,
                  child: Icon(_isFollowMode ? Icons.my_location : Icons.location_searching, 
                        color: _isDarkMode ? Colors.white : Colors.blueAccent),
                  onPressed: _recenterToCurrentLocation,
                ),
              ),

              // Status Bar
              Positioned(
                top: MediaQuery.of(context).padding.top + 10,
                left: 75,
                right: 75,
                child: Container(
                  decoration: BoxDecoration(
                    color: _statusColor.withOpacity(0.95),
                    borderRadius: BorderRadius.circular(16),
                    boxShadow: const [
                      BoxShadow(color: Colors.black26, blurRadius: 8, offset: Offset(0, 4))
                    ],
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.security_rounded, color: Colors.black87, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _statusText,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.black87,
                            fontWeight: FontWeight.w800,
                            fontSize: 14,
                            letterSpacing: 0.2,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              // Navigation Info Card
              Positioned(
                top: MediaQuery.of(context).padding.top + 80,
                left: 16,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        color: _isDarkMode ? Colors.black87 : Colors.white,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: _isDarkMode ? Colors.white10 : Colors.black12),
                        boxShadow: const [BoxShadow(color: Colors.black45, blurRadius: 10)],
                      ),
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _timeRemainingText,
                            style: TextStyle(
                              color: _isDarkMode ? Colors.greenAccent : Colors.green[700], 
                              fontWeight: FontWeight.w900, 
                              fontSize: 22
                            ),
                          ),
                          Text(
                            _distanceRemainingText,
                            style: TextStyle(
                              color: _isDarkMode ? Colors.white70 : Colors.black54, 
                              fontSize: 15, 
                              fontWeight: FontWeight.w500
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    // Clearly Labeled START ROUTE Button
                    SizedBox(
                      width: 170,
                      height: 52,
                      child: ElevatedButton.icon(
                        onPressed: _isSimulating ? _stopSimulation : _startSimulation,
                        icon: Icon(_isSimulating ? Icons.stop_rounded : Icons.play_arrow_rounded, color: Colors.white, size: 28),
                        label: Text(
                          _isSimulating ? "STOP ROUTE" : "START ROUTE", 
                          style: const TextStyle(fontWeight: FontWeight.w900, color: Colors.white, letterSpacing: 0.5)
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: _isSimulating ? Colors.redAccent : Colors.blueAccent,
                          elevation: 8,
                          shadowColor: Colors.blueAccent.withOpacity(0.5),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                        ),
                      ),
                    ),
                    if (_isSimulating)
                      Container(
                        margin: const EdgeInsets.only(top: 12),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: BoxDecoration(
                          color: _isDarkMode ? Colors.black87 : Colors.white,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: _isDarkMode ? Colors.white10 : Colors.black12),
                        ),
                        child: DropdownButton<int>(
                          value: _speedMultiplier,
                          underline: const SizedBox(),
                          dropdownColor: _isDarkMode ? Colors.grey[900] : Colors.white,
                          icon: Icon(Icons.speed, color: _isDarkMode ? Colors.white70 : Colors.blueAccent, size: 18),
                          items: [1, 2, 5, 10].map((int val) {
                            return DropdownMenuItem<int>(
                              value: val,
                              child: Text(
                                " ${val}x Speed", 
                                style: TextStyle(
                                  color: _isDarkMode ? Colors.white : Colors.black87, 
                                  fontSize: 13, 
                                  fontWeight: FontWeight.bold
                                )
                              ),
                            );
                          }).toList(),
                          onChanged: (val) {
                            setState(() {
                              _speedMultiplier = val!;
                            });
                            if (_isSimulating) _runSimulationLoop();
                          },
                        ),
                      ),
                  ],
                ),
              ),

              // Face Camera Overlay
              Positioned(
                top: MediaQuery.of(context).padding.top + 80,
                right: 16,
                width: 110,
                height: 145,
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: Colors.blueAccent.withOpacity(0.6), width: 3),
                    boxShadow: const [BoxShadow(color: Colors.black87, blurRadius: 15)],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(17),
                    child: FaceCamera(mlService: _mlService),
                  ),
                ),
              ),

              // Bottom Dashboard Panel
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(24, 25, 24, 45),
                  decoration: BoxDecoration(
                    color: _isDarkMode ? const Color(0xFF1A1A1A) : Colors.white,
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(40)),
                    boxShadow: [
                      BoxShadow(color: Colors.black.withOpacity(0.2), blurRadius: 25, spreadRadius: 5)
                    ],
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        flex: 6,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              "CURRENT SPEED", 
                              style: TextStyle(
                                color: _isDarkMode ? Colors.grey : Colors.black45, 
                                fontSize: 11, 
                                letterSpacing: 1.2, 
                                fontWeight: FontWeight.bold
                              )
                            ),
                            const SizedBox(height: 4),
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.baseline,
                                textBaseline: TextBaseline.alphabetic,
                                children: [
                                  Text(
                                    "$_currentSpeed",
                                    style: TextStyle(
                                      fontSize: 50, 
                                      fontWeight: FontWeight.w900, 
                                      color: _isDarkMode ? Colors.white : Colors.black87
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    "km/h", 
                                    style: TextStyle(
                                      color: _isDarkMode ? Colors.grey : Colors.black45, 
                                      fontSize: 16, 
                                      fontWeight: FontWeight.w500
                                    )
                                  ),
                                ],
                              ),
                            ),
                            Text(
                              "LIMIT: ${_ruleEngine.speedLimit} km/h",
                              style: TextStyle(
                                color: _currentSpeed > _ruleEngine.speedLimit ? Colors.redAccent : Colors.blueAccent, 
                                fontWeight: FontWeight.bold, 
                                fontSize: 11
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        flex: 4,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                decoration: BoxDecoration(
                                  color: drowsinessProvider.isDrowsy ? Colors.redAccent.withOpacity(0.2) : Colors.blueAccent.withOpacity(0.1),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: drowsinessProvider.isDrowsy ? Colors.redAccent : Colors.blueAccent.withOpacity(0.5), 
                                    width: 1.5
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      drowsinessProvider.isDrowsy ? Icons.warning_amber_rounded : Icons.verified_user_rounded, 
                                      size: 14, 
                                      color: drowsinessProvider.isDrowsy ? Colors.redAccent : Colors.blueAccent
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      drowsinessProvider.isDrowsy ? "DROWSY" : "ACTIVE",
                                      style: TextStyle(
                                        color: drowsinessProvider.isDrowsy ? Colors.redAccent : Colors.blueAccent, 
                                        fontSize: 11, 
                                        fontWeight: FontWeight.w900, 
                                        letterSpacing: 0.5
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              drowsinessProvider.isDrowsy ? "WAKE UP!" : (_currentSpeed > _ruleEngine.speedLimit ? "SLOW DOWN!" : "Safe Driving"),
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold, 
                                color: (drowsinessProvider.isDrowsy || _currentSpeed > _ruleEngine.speedLimit) ? Colors.redAccent : (_isDarkMode ? Colors.white : Colors.black87),
                                overflow: TextOverflow.ellipsis,
                              ),
                              maxLines: 1,
                            ),
                          ],
                        ),
                      )
                    ],
                  ),
                ),
              ),

              AlarmOverlay(isActive: drowsinessProvider.isDrowsy),
            ],
          ),
        );
      },
    );
  }
}
