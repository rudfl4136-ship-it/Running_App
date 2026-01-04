import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:flutter/services.dart';
import '../models/latlng_point.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../models/run_record.dart';
import '../models/run_metric_point.dart';
import '../../models/finish_response.dart';
import 'dart:math';
import '../models/course.dart';
import '../models/course_turn.dart';
import '../utils/course_metrics.dart';
import 'package:flutter_compass/flutter_compass.dart';

/* ============================================================
   🏃 러닝 상태 enum
   ============================================================ */

enum RunningStatus {
  idle, // 시작 전
  running, // 러닝 중
  paused, // 일시정지
  finished, // 종료됨
}

enum HudNavState {
  inactive, // 코스 근처 아님 → HUD 숨김
  onCourse, // 정상 안내
  offCourse, // 코스 이탈
  lapDone, // 랩 완료 순간 (트랙)
  wrongWay, // 🔥 추가
}

enum TurnAnnounceStage { none, approaching50, approaching20, immediate, passed }

/* ============================================================
   🏃 RunningProvider
   ============================================================ */
class RunningProvider extends ChangeNotifier {
  /* ---------- 코스 러닝 상태 ---------- */

  Course? _currentCourse;
  Course? get currentCourse => _currentCourse;

  bool get isCourseRunning => _currentCourse != null;

  // HUD 계산용
  int _currentCourseIndex = 0; // 내가 지금까지 온 코스 route index
  int get currentCourseIndex => _currentCourseIndex;

  double _courseProgressMeters = 0; // 코스 상에서 이동한 거리
  double get courseProgressKm => _courseProgressMeters / 1000;

  CourseTurn? _nextTurn;
  CourseTurn? get nextTurn => _nextTurn;

  TurnAnnounceState? _turnAnnounceState;

  /* ---------- 상태 ---------- */
  RunningStatus _status = RunningStatus.idle;
  RunningStatus get status => _status;

  bool _isSaving = false;
  bool get isSaving => _isSaving;

  bool _autoPaused = false;
  bool get autoPaused => _autoPaused;

  int _seconds = 0;
  int get seconds => _seconds;

  Timer? _timer;
  StreamSubscription<Position>? _positionSub;

  // 자동 일시정지 관련
  //Geolocator의 제공 클래스 Position
  Position? _lastPosition; // 마지막 위치 저장(private)
  Timer? _gpsSilenceWatcher;
  DateTime? _lastPositionTime;

  //  gps가 튈경우나 정지해있는 상태여도 거리가 올라갈걸 막기위한 변수
  double _pendingDistance = 0; // 🔥 작은 이동 임시 저장
  bool _gpsWeak = false; // 실내/터널 상태

  // 🔁 Track (repeat) mode
  int _currentLap = 1;
  int get currentLap => _currentLap;

  int? _targetLapCount; // optional (설정 안 하면 무한)
  int? get targetLapCount => _targetLapCount;

  bool _isLapDone = false;
  bool get isLapDone => _isLapDone;

  // 이 바퀴 기준 진행률 (0.0 ~ 1.0)
  double _lapProgress = 0.0;
  double get lapProgress => _lapProgress;

  // 🔥 캐시용 (한 바퀴 길이)
  double? _lapLengthMeters;

  // 🔥 wrongWay 상태
  // 방향이 완전히 반대일 때 진입
  bool _isWrongWay = false;
  bool get isWrongWay => _isWrongWay;

  // 사용자의 현재 바라보는 방향 (degrees)
  double? _userBearing;
  double? get userBearing => _userBearing;

  // HUD 시작 index (중간 시작 & 루프용)
  int _hudStartCourseIndex = 0;

  static const int autoPauseSeconds = 10; // 10초

  HudNavState _hudNavState = HudNavState.inactive;

  HudNavState get hudNavState => _hudNavState;
  int _wrongWayRecoverCount = 0;

  HudNavState? _lastSpokenHudState;
  TurnAnnounceStage? _lastSpokenTurnStage;

  // =======================
  // 🧭 사용자 방향 엔진
  // =======================

  // 센서 기반 heading (1순위)
  double? _sensorHeading;

  // GPS 이동 기반 heading (fallback, 2순위)
  double? _lastMovementBearing;

  double? get userHeading {
    // 1️⃣ 센서 기반 heading (최우선)
    if (_sensorHeading != null) {
      return _sensorHeading;
    }

    // 2️⃣ 이동 기반 fallback
    if (_lastMovementBearing != null) {
      return _lastMovementBearing;
    }

    // 3️⃣ 둘 다 없으면 방향 없음
    return null;
  }

  /* ---------- 데이터 ---------- */

  final List<LatLngPoint> _route = [];
  List<LatLngPoint> get route => List.unmodifiable(_route);

  final List<RunMetricPoint> _metrics = [];
  List<RunMetricPoint> get metrics => List.unmodifiable(_metrics);

  double _distanceMeters = 0.0;
  double get distanceKm => _distanceMeters / 1000.0;

  double _displayDistanceMeters = 0.0;
  double get displayDistanceKm => _displayDistanceMeters / 1000;

  double get averagePaceSec {
    if (_distanceMeters <= 0 || _seconds <= 0) return 0;
    final pace = _seconds / (_distanceMeters / 1000);
    if (pace.isNaN || pace.isInfinite) return 0;
    return pace;
  }

  //  ============================================================
  //  오프코스 화살표 회전 (radians)
  //  ============================================================
  double? get offCourseArrowRotationRad {
    final uh = userHeading;
    if (uh == null || offCourseRecoveryBearing == null) return null;

    double diff = offCourseRecoveryBearing! - uh;

    // -180 ~ 180 정규화
    if (diff > 180) diff -= 360;
    if (diff < -180) diff += 360;
    //    // degrees to radians 변환
    return diff * pi / 180;
  }

  final FirebaseFirestore _firestore = FirebaseFirestore.instance;

  //  ============================================================
  //  HUD 네비게이션 상태 (외부용)
  //  ============================================================
  HudNavState get effectiveHudState {
    if (_hudNavState == HudNavState.wrongWay) {
      return HudNavState.wrongWay;
    }

    if (_hudNavState == HudNavState.offCourse) {
      return HudNavState.offCourse;
    }

    if (_hudNavState == HudNavState.lapDone) {
      return HudNavState.lapDone;
    }

    if (_hudNavState == HudNavState.onCourse) {
      return HudNavState.onCourse;
    }

    return HudNavState.inactive;
  }

  /* ============================================================
     권한 체크
     ============================================================ */
  Future<bool> _checkPermission() async {
    //  위치 서비스 활성화 여부
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) return false;
    //  권한 상태 확인
    //perm 값들
    //denied → 거부됨 (다시 요청 가능)
    //deniedForever → 영구 거부 ❌
    //whileInUse → 앱 사용 중 허용
    //always → 항상 허용
    LocationPermission perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }

    return perm == LocationPermission.always ||
        perm == LocationPermission.whileInUse;
  }

  /* ============================================================
     러닝 시작
     ============================================================ */
  //Future로 비동기 처리
  Future<void> start() async {
    //  이미 러닝 중이면 무시
    //RunningStatus.idle 러닝전 상태에서만 시작 가능
    if (_status != RunningStatus.idle) return;

    //ture 권한 체크
    //false 권한 없음 → 시작 중단
    final ok = await _checkPermission();
    if (!ok) return;
    //  초기화
    _lastPosition = null;
    _lastPositionTime = DateTime.now(); // 🔥 중요

    // 자동 일시정지 플래그 초기화
    _autoPaused = false;
    // 러닝중으로 상태 변경
    _status = RunningStatus.running;
    notifyListeners();

    _startTimer();
    _startLocationStream();
    _startAutoPauseWatcher();
  }

  //  ============================================================
  //  자동 일시정지 감시자 시작
  //  ============================================================
  void _startAutoPauseWatcher() {
    _gpsSilenceWatcher?.cancel();

    _gpsSilenceWatcher = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_status != RunningStatus.running) return;
      if (_lastPositionTime == null) return;

      final diff = DateTime.now().difference(_lastPositionTime!).inSeconds;

      if (diff >= autoPauseSeconds) {
        debugPrint('⏸ 자동 일시정지 (GPS 무응답)');
        pause(auto: true);
      }
    });
  }

  /* ============================================================
     일시정지
     ============================================================ */

  void pause({bool auto = false}) {
    if (_status != RunningStatus.running) return;

    _timer?.cancel();
    _timer = null;

    _positionSub?.cancel();
    _positionSub = null;

    _gpsSilenceWatcher?.cancel();
    _gpsSilenceWatcher = null;

    _autoPaused = auto; // 🔥 핵심
    _status = RunningStatus.paused;

    HapticFeedback.mediumImpact();
    _displayDistanceMeters = _distanceMeters; // ⭐ 싱크
    debugPrint(auto ? '⏸ 자동 일시정지' : '⏸ 수동 일시정지');
    notifyListeners();
  }

  /* ============================================================
     재개
     ============================================================ */

  void resume() {
    if (_status != RunningStatus.paused) return;

    _autoPaused = false; // 🔥 중요

    _lastPosition = null;
    _lastPositionTime = DateTime.now();

    _startTimer();
    _startLocationStream();
    _startAutoPauseWatcher();

    _status = RunningStatus.running;

    HapticFeedback.lightImpact();
    notifyListeners();
  }
  /* ============================================================
    종료 + 저장
    ============================================================ */

  Future<FinishResponse> finish() async {
    // 🔥 코스 러닝 관련 초기화
    _currentCourse = null;
    _currentCourseIndex = 0;
    _courseProgressMeters = 0;
    _nextTurn = null;

    //  이미 종료되었거나 저장 중이면 무시
    if (_isSaving || _status == RunningStatus.finished) {
      return const FinishResponse(result: FinishResult.saveFailed);
    }

    if (_route.isEmpty || _distanceMeters <= 0) {
      return const FinishResponse(result: FinishResult.noData);
    }

    _gpsSilenceWatcher?.cancel();
    _gpsSilenceWatcher = null;
    _stopInternal();
    _status = RunningStatus.finished;

    HapticFeedback.heavyImpact();
    notifyListeners();

    try {
      final record = await _saveRun();
      return FinishResponse(result: FinishResult.success, record: record);
    } catch (_) {
      return const FinishResponse(result: FinishResult.saveFailed);
    }
  }

  StreamSubscription? _compassSub;

  void startCompass() {
    _compassSub = FlutterCompass.events?.listen((event) {
      if (event.heading == null) return;

      final newHeading = event.heading!;

      if (_sensorHeading == null) {
        _sensorHeading = newHeading;
      } else {
        _sensorHeading = _smoothHeading(_sensorHeading!, newHeading, 0.2);
      }

      notifyListeners(); // 🔥 HUD 즉시 반응
    });
  }

  void stopCompass() {
    _compassSub?.cancel();
  }

  double _smoothHeading(double prev, double next, double alpha) {
    double diff = next - prev;
    if (diff > 180) diff -= 360;
    if (diff < -180) diff += 360;
    return (prev + diff * alpha + 360) % 360;
  }

  /* ============================================================
    GPS 위치 처리
    ============================================================ */

  void _handleNewPosition(Position pos) {
    // ⛔ 러닝 중이 아닐 때는 무시
    if (_status != RunningStatus.running) return;

    // 위치 수신 시간 갱신
    final now = DateTime.now();
    // 마지막 수신 시간과 현재시간의 차이
    final timeDiffSec =
        _lastPositionTime == null
            ? 1
            : now.difference(_lastPositionTime!).inSeconds;
    // 마지막 수신 시간 갱신
    _lastPositionTime = now;

    // 🔥 1️⃣ 정확도 필터
    if (pos.accuracy > 20) {
      //  GPS 신호 약함
      _gpsWeak = true;
      _lastPosition = pos;
      _pendingDistance = 0;
      return;
    } else {
      _gpsWeak = false;
    }

    // 🔥 2️⃣ 위치 업데이트 간격 필터
    // 8초 이상 간격 → 터널 or GPS 재연결 가능성
    if (timeDiffSec > 8) {
      // 터널 or GPS 재연결 가능성
      _gpsWeak = true;

      _lastPosition = pos;
      _pendingDistance = 0;
      return;
    }
    // 쓰레기 데이터 필터링 통과 → 정상 위치 처리
    // 1,2 필터 통과 후 위치 처리
    // 최초 위치 처리
    if (_lastPosition == null) {
      _lastPosition = pos;
      return;
    }

    // position → LatLngPoint 변환
    // position으로 만들어진 위치데이터를 의존성 없는 LatLngPoint로 변환
    final newPoint = LatLngPoint(
      lat: pos.latitude,
      lng: pos.longitude,
      altitude: pos.altitude,
    );

    // 기존 위치(_route.last)와 비교
    if (_route.isNotEmpty) {
      final last = _route.last;
      // 두 지점 간 거리 계산
      final segment = Geolocator.distanceBetween(
        last.lat,
        last.lng,
        newPoint.lat,
        newPoint.lng,
      );

      // 🔥 3️⃣ 거리 필터
      if (segment < 1) {
        // 1m 미만 → GPS 흔들림
        _lastPosition = pos; // 기준은 갱신
        return;
      }

      if (segment > 50) {
        // 순간이동급 → GPS 오류
        _lastPosition = pos;
        _pendingDistance = 0;
        return;
      }

      //_distanceMeters += segment;
      // 🔥 4️⃣ 작은 이동 누적
      _pendingDistance += segment;

      // 3m 이상 누적되면 실제 이동으로 인정
      if (_pendingDistance >= 3) {
        _distanceMeters += _pendingDistance;
        _pendingDistance = 0;
      }

      // 🔄 정상 이동 → 기존 로직 계속
      _lastPosition = pos;
      final distanceKm = _distanceMeters / 1000;

      // 🔥 핵심: 페이스/고도 데이터 포인트 추가
      //  5m 이상 이동했을 때만 추가
      if (_seconds > 0 && _distanceMeters >= 0.005) {
        final paceSec = _seconds / distanceKm;
        if (!paceSec.isNaN && !paceSec.isInfinite) {
          _metrics.add(
            RunMetricPoint(
              distanceKm: distanceKm,
              paceSec: paceSec,
              altitude: pos.altitude,
            ),
          );
        }
      }
    }

    _route.add(newPoint);

    // 📐 사용자 진행 방향(bearing) 계산
    // 기록된 _route가 2개 이상일 때만 계산
    if (_route.length >= 2) {
      final prev = _route[_route.length - 2]; // 마지막 2개 지점 사용
      final curr = _route.last; // 마지막 지점

      //방위각 계산
      final segment = Geolocator.distanceBetween(
        prev.lat,
        prev.lng,
        curr.lat,
        curr.lng,
      );

      // 충분히 이동했을 때만 fallback 갱신
      if (segment > 3) {
        _lastMovementBearing = calculateBearing(prev, curr);
      }
    }

    // 🔥 wrongWay 판단
    final distanceToCourse = _distanceToNearestCoursePoint(pos);

    // 선택된 코스가 있고
    // 현재 달리기한 코스 포인트가 2개 이상이거나
    // 현재 코스인덱스가 전체 코스인덱스에서 이전일 경우
    if (_currentCourse != null &&
        _route.length >= 2 &&
        _currentCourseIndex < _currentCourse!.route.length - 1) {
      final userPrev = _route[_route.length - 2]; // 바로 이전 지점
      final userCurr = _route.last; // 현재 지점

      final courseA = _currentCourse!.route[_currentCourseIndex]; //  현재 코스 지점
      final courseB =
          _currentCourse!.route[_currentCourseIndex + 1]; // 다음 코스 지점

      final userDir = _getUserDirectionPoint(seconds: 5);
      if (userDir == null) return;

      final dot = _calculateDirectionDotProduct(
        LatLngPoint(lat: 0, lng: 0, altitude: 0),
        userDir,
        courseA,
        courseB,
      );

      // 사용자 이동 방향과 코스 진행 방향의 내적 계산
      /*
      final dot = _calculateDirectionDotProduct(
        userPrev,
        userCurr,
        courseA,
        courseB,
      );
      */
      // ---------------------------------------------
      // 1️⃣ wrongWay 진입 판단 (아직 wrongWay가 아닐 때만)
      // ---------------------------------------------
      if (!_isWrongWay &&
          dot < -0.1 && // 방향이 명확히 반대
          distanceToCourse < 30) {
        // 코스 근처일 때만
        _isWrongWay = true;
        _wrongWayRecoverCount = 0;
        _hudNavState = HudNavState.wrongWay;
        _onHudStateChanged(_hudNavState);
        // NOTE: notifyListeners()는 handleNewPosition() 말미에서 일괄 호출
        //notifyListeners();
      }
      // ---------------------------------------------
      // 2️⃣ wrongWay 복귀 판단 (wrongWay 상태일 때만)
      // ---------------------------------------------
      else if (_isWrongWay) {
        if (dot > 0.3 && distanceToCourse < 20) {
          _wrongWayRecoverCount++;

          if (_wrongWayRecoverCount >= 3) {
            _isWrongWay = false;
            _wrongWayRecoverCount = 0;
            _hudNavState = HudNavState.onCourse;
            _onHudStateChanged(_hudNavState);
            // NOTE: notifyListeners()는 handleNewPosition() 말미에서 일괄 호출
            //notifyListeners();
          }
        } else {
          // 조건이 깨지면 카운트 리셋
          _wrongWayRecoverCount = 0;
        }
      }
    }

    // 🔥 코스 진행 업데이트 (이게 엔진이다)
    // NOTE: wrongWay 상태에서는 코스 진행률을 업데이트하지 않음
    // NOTE: wrongWay 상태에서는 HUD 상태 머신 자동 전환 금지
    if (_currentCourse != null && _hudNavState != HudNavState.wrongWay) {
      _updateCourseProgress(newPoint);
    }

    // 🔥 회전 안내
    final distance = hudDistanceToNextTurnM;
    if (distance != null) {
      _updateTurnAnnounce(distance);
    }

    // 🔥 HUD 상태
    //final distanceToCourse = _distanceToNearestCoursePoint(pos);
    _updateHudNavState(distanceToCourse);

    notifyListeners();
  }

  /* ============================================================
     내부 헬퍼
     ============================================================ */

  //  사용자 진행 방향 벡터 계산 (seconds 초 전과 현재 위치 차이)
  // 1초전 위치계산은 너무 민감해서 5초전 위치와 현재 위치 차이로 계산
  LatLngPoint? _getUserDirectionPoint({int seconds = 5}) {
    if (_route.length < seconds + 1) return null;

    // seconds 초 전 위치
    final from = _route[_route.length - 1 - seconds];
    final to = _route.last;

    return LatLngPoint(
      lat: to.lat - from.lat,
      lng: to.lng - from.lng,
      altitude: 0,
    );
  }

  //  ============================================================
  //  코스 상에서 가장 가까운 지점까지의 거리 (meters)
  //  ============================================================
  double _distancePointToSegment(LatLngPoint p, LatLngPoint a, LatLngPoint b) {
    final px = p.lat;
    final py = p.lng;
    final ax = a.lat;
    final ay = a.lng;
    final bx = b.lat;
    final by = b.lng;

    final abx = bx - ax;
    final aby = by - ay;
    final apx = px - ax;
    final apy = py - ay;

    final abLenSq = abx * abx + aby * aby;
    if (abLenSq == 0) {
      return Geolocator.distanceBetween(px, py, ax, ay);
    }

    final t = (apx * abx + apy * aby) / abLenSq;
    final clampedT = t.clamp(0.0, 1.0);

    final closestX = ax + clampedT * abx;
    final closestY = ay + clampedT * aby;

    return Geolocator.distanceBetween(px, py, closestX, closestY);
  }

  void _startTimer() {
    // timer가 이미 있으면 취소
    _timer?.cancel(); // 🔥 핵심
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      _seconds++;

      // 🔥 표시용 거리 보간
      if (_distanceMeters > _displayDistanceMeters) {
        final diff = _distanceMeters - _displayDistanceMeters;

        // 한 번에 다 따라잡지 않고 일부만 증가
        _displayDistanceMeters += min(diff, 1.2);
      }
      notifyListeners();
    });
  }

  //  ============================================================
  //  위치 스트림 시작
  //  ============================================================
  void _startLocationStream() {
    // 현재 위치가 바뀔때마다 호출되는 스트림 구독 시작
    _positionSub = Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.best,
        distanceFilter: 0, //   0미터마다 업데이트
      ),
      //_handleNewPosition 에서 처리
    ).listen(_handleNewPosition);
  }

  void _stopInternal() {
    _timer?.cancel();
    _timer = null;

    _positionSub?.cancel();
    _positionSub = null;
  }

  /* ============================================================
     Firestore 저장
     ============================================================ */

  Future<RunRecord?> _saveRun() async {
    if (_route.isEmpty || _distanceMeters <= 0) return null;

    _isSaving = true;
    notifyListeners();

    final record = RunRecord(
      route: List.from(_route),
      distanceMeters: _distanceMeters,
      durationSeconds: _seconds,
      metrics: List.from(_metrics),
      averagePaceSec: averagePaceSec.round(),
      date: DateTime.now(),
    );

    await _firestore
        .collection('users')
        .doc('temp_user') // 🔥 Auth 적용 시 uid로 변경
        .collection('running_records')
        .add(record.toJson());

    _isSaving = false;
    notifyListeners();

    // 저장후
    return record; // 🔥 핵심
  }

  /* ============================================================
     리셋
     ============================================================ */

  void reset() {
    _seconds = 0;
    _distanceMeters = 0;
    _route.clear();
    _metrics.clear();
    _gpsSilenceWatcher?.cancel();
    _gpsSilenceWatcher = null;
    _lastPositionTime = null;
    _status = RunningStatus.idle;
    _autoPaused = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _positionSub?.cancel();
    _gpsSilenceWatcher?.cancel(); // 추가하면 더 완벽
    super.dispose();
  }

  void startWithCourse(Course course) async {
    // 🔥 완전 초기화
    reset();
    _hudNavState = HudNavState.onCourse;
    _currentCourse = course;

    // 🔥 중간 시작 대응
    _hudStartCourseIndex = _findNearestRouteIndex();
    _currentCourseIndex = _hudStartCourseIndex;
    _courseProgressMeters = calculateCourseLengthMeters(
      course.route.sublist(0, _hudStartCourseIndex),
    );

    // 🔁 트랙 초기화
    _currentLap = 1;
    _isLapDone = false;
    _lapProgress = 0;

    // 🔥 턴 안내 상태 초기화
    _turnAnnounceState =
        _nextTurn != null ? TurnAnnounceState(turn: _nextTurn!) : null;
    _lastSpokenTurnStage = null;
    notifyListeners();

    // 🔥 기존 러닝 시작 로직 재사용
    await start();
  }

  //  ============================================================
  //  코스 진행도 업데이트
  //  ============================================================
  void _updateCourseProgress(LatLngPoint current) {
    final courseRoute = _currentCourse!.route;
    if (_currentCourseIndex >= courseRoute.length - 1) return;

    final currPoint = courseRoute[_currentCourseIndex];
    final nextPoint = courseRoute[_currentCourseIndex + 1];

    final segmentLength = Geolocator.distanceBetween(
      currPoint.lat,
      currPoint.lng,
      nextPoint.lat,
      nextPoint.lng,
    );

    final distanceToNext = Geolocator.distanceBetween(
      current.lat,
      current.lng,
      nextPoint.lat,
      nextPoint.lng,
    );

    final progressedOnSegment = max(0, segmentLength - distanceToNext);

    // 🔥 핵심: segment 내부 진행 반영
    final newProgress =
        calculateCourseLengthMeters(
          courseRoute.sublist(0, _currentCourseIndex),
        ) +
        progressedOnSegment;

    _courseProgressMeters = newProgress;

    // 다음 포인트 도착 처리
    if (distanceToNext < 8) {
      _currentCourseIndex++;

      _nextTurn =
          _currentCourse!.turns
              .where((t) => t.routeIndex > _currentCourseIndex)
              .toList()
              .firstOrNull;

      // 🔥 회전 통과 처리
      _turnAnnounceState?.stage = TurnAnnounceStage.passed;
      _lastSpokenTurnStage = null;
    }

    _turnAnnounceState =
        _nextTurn != null ? TurnAnnounceState(turn: _nextTurn!) : null;

    if (_currentCourse!.loopMode == CourseLoopMode.repeat) {
      final lapLength = calculateCourseLengthMeters(_currentCourse!.route);

      if (lapLength > 0) {
        final progressedThisLap = _courseProgressMeters % lapLength;
        _lapProgress = (progressedThisLap / lapLength).clamp(0.0, 1.0);
        _lapLengthMeters ??= lapLength;

        // 🔁 랩 완료 감지
        if (_lapProgress >= 0.98 && !_isLapDone) {
          _isLapDone = true;
          _hudNavState = HudNavState.lapDone;
          _speak('$_currentLap 랩 완료', strongHaptic: true);
          //notifyListeners();

          HapticFeedback.mediumImpact();

          Future.delayed(const Duration(seconds: 1), () {
            _currentLap++;
            _isLapDone = false;
            _hudNavState = HudNavState.onCourse;
            //notifyListeners();
          });
        }
      }
    }
    // NOTE: notifyListeners는 handleNewPosition()에서 일괄 처리
    //notifyListeners();
  }

  //  ============================================================
  //  다음 턴까지의 거리 (meters)
  //  ============================================================
  double? get hudDistanceToNextTurnM {
    if (_currentCourse == null || _nextTurn == null) return null;

    final nextTurnDistance = _nextTurn!.distanceFromStart;
    final remaining = nextTurnDistance - _courseProgressMeters;

    if (remaining.isNaN || remaining.isInfinite) return null;
    return max(0, remaining);
  }

  double? get courseBearing {
    if (_currentCourse == null) return null;
    if (_currentCourseIndex >= _currentCourse!.route.length - 1) return null;

    final a = _currentCourse!.route[_currentCourseIndex];
    final b = _currentCourse!.route[_currentCourseIndex + 1];

    return calculateBearing(a, b);
  }

  double? get targetBearing {
    if (_currentCourse == null) return null;

    final user = _route.last;
    final target = _currentCourse!.route[_currentCourseIndex + 1];

    return calculateBearing(user, target);
  }

  //  ============================================================
  //  HUD 화살표 회전 (radians)
  //  ============================================================
  double? get hudArrowRotationRad {
    final tb = targetBearing;
    final uh = userHeading;

    if (tb == null || uh == null) return null;

    double diff = tb - uh;

    if (diff > 180) diff -= 360;
    if (diff < -180) diff += 360;

    // 🔥 다음 회전 방향 보정 (onCourse만)
    if (_hudNavState == HudNavState.onCourse && _nextTurn != null) {
      diff += _turnBiasDeg(_nextTurn!.type, hudTurnStage);
    }
    return diff * pi / 180;
  }

  //  ============================================================
  //  회전 편향도 (degrees)   보정 각도 계산 함수 추가
  //  ============================================================
  double _turnBiasDeg(TurnType type, TurnAnnounceStage? stage) {
    final isImmediate = stage == TurnAnnounceStage.immediate;

    switch (type) {
      case TurnType.left:
        return isImmediate ? -60 : -30;
      case TurnType.right:
        return isImmediate ? 60 : 30;
      case TurnType.straight:
        return 0;
    }
  }

  //============================================================
  //    효과적인 HUD 화살표 회전 (외부용)
  //============================================================
  double? get effectiveHudArrowRotation {
    if (_hudNavState == HudNavState.wrongWay) {
      return pi; // U턴
    }

    if (_hudNavState == HudNavState.offCourse) {
      return offCourseArrowRotationRad ?? hudArrowRotationRad;
    }

    return hudArrowRotationRad;
  }

  double? get offCourseRecoveryBearing {
    if (_currentCourse == null) return null;

    final route = _currentCourse!.route;
    if (_currentCourseIndex >= route.length - 1) return null;
    if (_lastPosition == null) return null;

    final user = LatLngPoint(
      lat: _lastPosition!.latitude,
      lng: _lastPosition!.longitude,
      altitude: _lastPosition!.altitude,
    );

    double minDistance = double.infinity;
    int bestIndex = -1;

    // 🔥 "앞쪽 segment"만 탐색
    final start = _currentCourseIndex;
    final end = min(_currentCourseIndex + 5, route.length - 1);

    for (int i = start; i < end; i++) {
      final a = route[i];
      final b = route[i + 1];

      final d = _distancePointToSegment(user, a, b);
      if (d < minDistance) {
        minDistance = d;
        bestIndex = i;
      }
    }

    if (bestIndex == -1) return null;

    // 👉 선택된 forward segment의 방향
    final from = route[bestIndex];
    final to = route[bestIndex + 1];

    return calculateBearing(from, to); // degrees
  }

  String get hudNextTurnLabel {
    if (_nextTurn == null) return '';

    switch (_nextTurn!.type) {
      case TurnType.left:
        return '좌회전';
      case TurnType.right:
        return '우회전';
      case TurnType.straight:
        return '직진';
    }
  }

  double get hudCourseProgressRatio {
    if (_currentCourse == null) return 0;

    final totalMeters = calculateCourseLengthMeters(_currentCourse!.route);
    if (totalMeters <= 0) return 0;

    return (_courseProgressMeters / totalMeters).clamp(0.0, 1.0);
  }

  double get hudCourseTotalKm {
    if (_currentCourse == null) return 0;
    return calculateCourseLengthKm(_currentCourse!.route);
  }

  double get hudCourseRemainingKm {
    if (_currentCourse == null) return 0;
    final remaining = hudCourseTotalKm - (_courseProgressMeters / 1000);
    return max(0, remaining);
  }

  bool get hudIsCourseFinished {
    if (_currentCourse == null) return false;
    return _currentCourseIndex >= _currentCourse!.route.length - 1;
  }

  //  ============================================================
  //  HUD 사용 가능 여부
  //  ============================================================
  bool get hudAvailable {
    return _currentCourse != null && _status == RunningStatus.running;
  }

  TurnAnnounceStage? get hudTurnStage => _turnAnnounceState?.stage;
  /*
  void _updateTurnAnnounce(double distanceToTurn) {
    if (_turnAnnounceState == null) return;

    final state = _turnAnnounceState!;

    // 이미 지난 회전이면 무시
    if (state.stage == TurnAnnounceStage.passed) return;

    if (distanceToTurn <= 5 &&
        state.stage.index < TurnAnnounceStage.immediate.index) {
      state.stage = TurnAnnounceStage.immediate;
      _onImmediateTurn();
    } else if (distanceToTurn <= 20 &&
        state.stage.index < TurnAnnounceStage.approaching20.index) {
      state.stage = TurnAnnounceStage.approaching20;
      _onApproachingTurn(20);
    } else if (distanceToTurn <= 50 &&
        state.stage.index < TurnAnnounceStage.approaching50.index) {
      state.stage = TurnAnnounceStage.approaching50;
      _onApproachingTurn(50);
    }
  }
*/
  void _updateTurnAnnounce(double distanceToTurn) {
    if (_turnAnnounceState == null) return;

    final state = _turnAnnounceState!;

    // 이미 지난 회전이면 무시
    if (state.stage == TurnAnnounceStage.passed) return;

    // 🚨 즉시 회전 (최우선)
    if (distanceToTurn <= 5 &&
        state.stage.index < TurnAnnounceStage.immediate.index) {
      state.stage = TurnAnnounceStage.immediate;
      _onTurnStageChanged(state.stage);
      return;
    }

    // ⚠️ 20m 접근
    if (distanceToTurn <= 20 &&
        state.stage.index < TurnAnnounceStage.approaching20.index) {
      state.stage = TurnAnnounceStage.approaching20;
      _onTurnStageChanged(state.stage);
      return;
    }

    // ℹ️ 50m 접근 (UI만, TTS 없음)
    if (distanceToTurn <= 50 &&
        state.stage.index < TurnAnnounceStage.approaching50.index) {
      state.stage = TurnAnnounceStage.approaching50;
      // ❌ TTS 호출 없음
      return;
    }
  }
  /*
  void _onApproachingTurn(int meters) {
    debugPrint('➡️ ${meters}m 후 ${hudNextTurnLabel}');
    if (meters == 20) {
      _speak('20미터 후 ${hudNextTurnLabel}');
    } else if (meters == 50) {
      _speak('50미터 후 ${hudNextTurnLabel}');
    }
    // TODO: TTS / 햅틱
  }

  void _onImmediateTurn() {
    _speak('지금 ${hudNextTurnLabel}하세요', strongHaptic: true);    
    debugPrint('🚨 지금 ${hudNextTurnLabel}');
    // TODO: 강한 햅틱 + 음성
  }
  */

  //    ============================================================
  //    코스 상에서 가장 가까운 지점 인덱스 찾기
  //    ============================================================
  int _findNearestRouteIndex() {
    if (_currentCourse == null) return 0;
    final route = _currentCourse!.route;
    if (route.length < 2) return 0;
    if (_lastPosition == null) return 0;

    final px = _lastPosition!.latitude;
    final py = _lastPosition!.longitude;

    double minDistance = double.infinity;
    int nearestIndex = 0;

    for (int i = 0; i < route.length - 1; i++) {
      final a = route[i];
      final b = route[i + 1];

      final ax = a.lat;
      final ay = a.lng;
      final bx = b.lat;
      final by = b.lng;

      final abx = bx - ax;
      final aby = by - ay;
      final apx = px - ax;
      final apy = py - ay;

      final abLenSq = abx * abx + aby * aby;
      if (abLenSq == 0) continue;

      // projection 비율
      final t = (apx * abx + apy * aby) / abLenSq;

      double closestX;
      double closestY;

      if (t < 0) {
        closestX = ax;
        closestY = ay;
      } else if (t > 1) {
        closestX = bx;
        closestY = by;
      } else {
        closestX = ax + t * abx;
        closestY = ay + t * aby;
      }

      final dist = Geolocator.distanceBetween(px, py, closestX, closestY);

      if (dist < minDistance) {
        minDistance = dist;
        nearestIndex = i;
      }
    }

    // 안전 보정
    if (nearestIndex >= route.length - 1) {
      nearestIndex = route.length - 2;
    }

    return nearestIndex;
  }

  /*
  void _updateHudNavState(double distanceToCourse) {
    _hudNavState = HudNavState.offCourse;
    _onHudStateChanged(_hudNavState);
  }
  */
  void _updateHudNavState(double distanceToCourse) {
    // wrongWay는 최우선, 자동 변경 금지
    // NOTE: wrongWay 상태에서는 HUD 상태 머신 자동 전환 금지
    // (wrongWay 해제는 전용 로직에서만 처리)
    if (_hudNavState == HudNavState.wrongWay) {
      // 너무 멀어지면 offCourse로 강제 전환
      if (distanceToCourse > 50) {
        _isWrongWay = false;
        _wrongWayRecoverCount = 0;
        _hudNavState = HudNavState.offCourse;
        _onHudStateChanged(_hudNavState);
        notifyListeners();
      }
      return;
    }

    switch (_hudNavState) {
      case HudNavState.inactive:
        if (distanceToCourse < 30) {
          _hudNavState = HudNavState.onCourse;
          _onHudStateChanged(_hudNavState);
        }
        break;

      case HudNavState.onCourse:
        if (distanceToCourse > 40) {
          _hudNavState = HudNavState.offCourse;
          _onHudStateChanged(_hudNavState);
        }
        break;

      case HudNavState.offCourse:
        if (distanceToCourse < 20) {
          _reAlignCourseAfterRejoin();
          _hudNavState = HudNavState.onCourse;
          _onHudStateChanged(_hudNavState);
        }
        break;

      case HudNavState.lapDone:
        // 타이머로 복귀됨
        break;

      case HudNavState.wrongWay:
        break;
    }
  }

  //  ============================================================
  //  코스 상에서 가장 가까운 지점까지의 거리 (meters)
  //  ============================================================
  double _distanceToNearestCoursePoint(Position pos) {
    if (_currentCourse == null) return double.infinity;

    double minDist = double.infinity;

    // 코스의 모든 지점과 현재위치 사이의 거리 계산
    for (final p in _currentCourse!.route) {
      final d = Geolocator.distanceBetween(
        pos.latitude,
        pos.longitude,
        p.lat,
        p.lng,
      );
      // 가장 가까운 거리 갱신
      if (d < minDist) minDist = d;
    }

    return minDist;
  }

  void _reAlignCourseAfterRejoin() {
    if (_currentCourse == null) return;

    // 1️⃣ 가장 가까운 route index 재계산
    final newIndex = _findNearestRouteIndex();
    _currentCourseIndex = newIndex;

    // 2️⃣ 코스 진행 거리 재계산
    _courseProgressMeters = calculateCourseLengthMeters(
      _currentCourse!.route.sublist(0, newIndex),
    );

    // 3️⃣ 다음 회전 재설정
    _nextTurn =
        _currentCourse!.turns
            .where((t) => t.routeIndex > newIndex)
            .toList()
            .firstOrNull;

    // 4️⃣ 회전 안내 상태 리셋
    _turnAnnounceState =
        _nextTurn != null ? TurnAnnounceState(turn: _nextTurn!) : null;

    // 5️⃣ 트랙 러닝이면 lap 기준도 자연스럽게 이어짐
    // (_courseProgressMeters 기반 % lapLength 로 계산됨)
    _lastSpokenTurnStage = null;
    debugPrint('🔁 코스 복귀 → index=$newIndex');
  }

  //  ============================================================
  //  사용자 이동 방향과 코스 진행 방향의 내적 계산
  //  ============================================================
  double _calculateDirectionDotProduct(
    LatLngPoint from,
    LatLngPoint to,
    LatLngPoint courseA,
    LatLngPoint courseB,
  ) {
    // 사용자 이동 벡터
    final ux = to.lat - from.lat;
    final uy = to.lng - from.lng;

    // 코스 진행 벡터
    final cx = courseB.lat - courseA.lat;
    final cy = courseB.lng - courseA.lng;

    final uLen = sqrt(ux * ux + uy * uy);
    final cLen = sqrt(cx * cx + cy * cy);

    if (uLen == 0 || cLen == 0) return 0;

    return (ux * cx + uy * cy) / (uLen * cLen);
  }

  // 두 지점 간의 방위각 계산 (0~360도)
  double calculateBearing(LatLngPoint from, LatLngPoint to) {
    // 출발지점과 도착지점의 위도, 경도를 라디안으로 변환
    // 위도 *라디안( 파이 / 180)
    final lat1 = from.lat * pi / 180;
    final lat2 = to.lat * pi / 180;
    // 경도 차이 라디안 계산
    // 출발지점 기준 동쪽 서쪽으로 얼마큼 이동했는지
    final dLon = (to.lng - from.lng) * pi / 180;

    final y = sin(dLon) * cos(lat2);
    final x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon);

    final bearingRad = atan2(y, x);
    final bearingDeg = (bearingRad * 180 / pi + 360) % 360;

    return bearingDeg; // 0~360
  }

  DateTime? _lastTtsTime;
  static const int _ttsCooldownSeconds = 4;

  bool _canSpeak() {
    if (_lastTtsTime == null) return true;
    return DateTime.now().difference(_lastTtsTime!).inSeconds >=
        _ttsCooldownSeconds;
  }

  Future<void> _speak(String text, {bool strongHaptic = false}) async {
    if (!_canSpeak()) return;

    _lastTtsTime = DateTime.now();

    if (strongHaptic) {
      HapticFeedback.heavyImpact();
    } else {
      HapticFeedback.lightImpact();
    }

    // 🔊 실제 TTS (flutter_tts 연결 시)
    debugPrint('🔊 TTS: $text');

    // TODO: flutter_tts.speak(text);
  }

  void _onHudStateChanged(HudNavState newState) {
    if (_lastSpokenHudState == newState) return;

    switch (newState) {
      case HudNavState.offCourse:
        _speak('코스를 이탈했습니다');
        break;

      case HudNavState.onCourse:
        _speak('코스로 복귀했습니다');
        break;

      case HudNavState.lapDone:
        _speak('$_currentLap 랩 완료', strongHaptic: true);
        break;

      case HudNavState.wrongWay:
        _speak('역방향입니다. 방향을 돌려주세요', strongHaptic: true);
        break;

      default:
        break;
    }

    _lastSpokenHudState = newState;
  }

  void _onTurnStageChanged(TurnAnnounceStage stage) {
    // 🔒 같은 단계는 다시 말하지 않음
    if (_lastSpokenTurnStage == stage) return;

    switch (stage) {
      case TurnAnnounceStage.approaching20:
        _speak('20미터 후 ${hudNextTurnLabel}');
        break;

      case TurnAnnounceStage.immediate:
        _speak('지금 ${hudNextTurnLabel}하세요', strongHaptic: true);
        break;

      default:
        break;
    }

    _lastSpokenTurnStage = stage;
  }
}

class TurnAnnounceState {
  final CourseTurn turn;
  TurnAnnounceStage stage;

  TurnAnnounceState({required this.turn, this.stage = TurnAnnounceStage.none});
}
