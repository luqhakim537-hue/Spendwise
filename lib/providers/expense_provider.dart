import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import '../models/budget.dart';
import '../models/expense.dart';
import '../services/notification_service.dart';

class ExpenseProvider with ChangeNotifier {
  final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  final FirebaseAuth _auth = FirebaseAuth.instance;
  StreamSubscription<User?>? _authSubscription;
  final Set<String> _sentAlertKeys = {};

  List<Expense> _expenses = [];
  Budget? _budget;
  String? _userId;

  List<Expense> get expenses => _expenses;
  Budget? get budget => _budget;

  double get totalExpenses => _expenses.fold(0, (sum, expense) => sum + expense.amount);
  double get remainingBudget => (_budget?.amount ?? 0) - totalExpenses;


DateTime get _today {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day);
}

double get dailyExpenses {
  return _expenses
      .where((expense) =>
          expense.date.year == _today.year &&
          expense.date.month == _today.month &&
          expense.date.day == _today.day)
      .fold(0.0, (sum, expense) => sum + expense.amount);
}

double get monthlyExpenses {
  final now = DateTime.now();

  return _expenses
      .where((expense) =>
          expense.date.year == now.year &&
          expense.date.month == now.month)
      .fold(0.0, (sum, expense) => sum + expense.amount);
}

double get remainingDailyLimit {
  return (_budget?.dailyLimit ?? 0) - dailyExpenses;
}

double get remainingMonthlyLimit {
  return (_budget?.amount ?? 0) - monthlyExpenses;
}

double get dailyProgress {
  final limit = _budget?.dailyLimit ?? 0;
  if (limit <= 0) return 0;

  return (dailyExpenses / limit).clamp(0.0, 1.0);
}

double get monthlyProgress {
  final limit = _budget?.amount ?? 0;
  if (limit <= 0) return 0;

  return (monthlyExpenses / limit).clamp(0.0, 1.0);
}

bool get isDailyLimitExceeded {
  final limit = _budget?.dailyLimit ?? 0;
  return limit > 0 && dailyExpenses > limit;
}

bool get isMonthlyLimitExceeded {
  final limit = _budget?.amount ?? 0;
  return limit > 0 && monthlyExpenses > limit;
}


  ExpenseProvider() {
    _authSubscription = _auth.authStateChanges().listen(_handleAuthChanged);
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    super.dispose();
  }

  Future<void> _handleAuthChanged(User? user) async {
    _userId = user?.uid;
    if (_userId == null) {
      _expenses = [];
      _budget = null;
      notifyListeners();
      return;
    }

    await _loadData();
  }

  Future<void> _loadData() async {
    if (_userId == null) {
      return;
    }

    final snapshot = await _firestore.collection('users').doc(_userId).get();
    final data = snapshot.data();

    _sentAlertKeys.clear();

    if (data != null && data['budgetAlertKeys'] is List) {
      _sentAlertKeys.addAll(
        (data['budgetAlertKeys'] as List).cast<String>(),
      );
    }

    _expenses = [];
    _budget = null;

    if (data != null && data['expenses'] is List) {
      final expensesData = data['expenses'] as List<dynamic>;
      _expenses = expensesData
          .map((item) => Expense.fromFirestore(Map<String, dynamic>.from(item as Map), null))
          .toList();
    }

    if (data != null && data['budget'] is Map) {
      _budget = Budget.fromFirestore(Map<String, dynamic>.from(data['budget'] as Map));
    }

    notifyListeners();
  }

  Future<void> _saveExpenses() async {
    if (_userId == null) {
      return;
    }

    await _firestore.collection('users').doc(_userId).set(
      {'expenses': _expenses.map((expense) => expense.toFirestore()).toList()},
      SetOptions(merge: true),
    );
  }

  Future<void> _saveBudget() async {
    if (_userId == null) {
      return;
    }

    final userDoc = _firestore.collection('users').doc(_userId);
    if (_budget != null) {
      await userDoc.set({'budget': _budget!.toFirestore()}, SetOptions(merge: true));
    } else {
      await userDoc.update({'budget': FieldValue.delete()});
    }
  }

  
  Future<void> addExpense(Expense expense) async {
    final previousDaily = dailyExpenses;
    final previousMonthly = monthlyExpenses;

    _expenses.add(expense);

    await _saveExpenses();

    // Only check alerts for expenses dated today.
    final now = DateTime.now();

    final isToday =
      expense.date.year == now.year &&
      expense.date.month == now.month &&
      expense.date.day == now.day;

    if (isToday) {
      await _checkBudgetAlerts(
        previousDaily: previousDaily,
        previousMonthly: previousMonthly,
      );
    }

    notifyListeners();
  }


  Future<void> deleteExpense(Expense expense) async {
    _expenses.remove(expense);
    await _saveExpenses();
    notifyListeners();
  }

  Future<void> setBudget(Budget budget) async {
    _budget = budget;
    await _saveBudget();
    notifyListeners();
  }

  List<Map<String, dynamic>> getCategoryExpenses() {
    final categoryTotals = <String, double>{};
    for (var expense in _expenses) {
      categoryTotals[expense.category] = (categoryTotals[expense.category] ?? 0) + expense.amount;
    }
    return categoryTotals.entries.map((e) => {'category': e.key, 'amount': e.value}).toList();
  }

  static List<Expense> filterExpensesForDay(List<Expense> expenses, DateTime day) {
    final targetDay = DateTime(day.year, day.month, day.day);
    return expenses.where((expense) {
      final expenseDay = DateTime(expense.date.year, expense.date.month, expense.date.day);
      return expenseDay == targetDay;
    }).toList();
  }


Future<void> _checkSingleLimit({
  required String type,
  required double before,
  required double after,
  required double limit,
  required String periodKey,
}) async {
  if (limit <= 0) return;

  String? level;
  late String title;
  late String body;

  if (before <= limit && after > limit) {
    level = 'exceeded';
    title = '$type Spending Limit Exceeded!';
    body =
        'You spent RM ${after.toStringAsFixed(2)}. '
        'You are RM ${(after - limit).toStringAsFixed(2)} '
        'over your limit.';
  } else if (before < limit && after >= limit) {
    level = 'reached';
    title = '$type Spending Limit Reached!';
    body =
        'You have reached your $type spending limit of '
        'RM ${limit.toStringAsFixed(2)}.';
  } else if (before < limit * 0.8 && after >= limit * 0.8) {
    level = 'warning';
    title = '$type Budget Warning';
    body =
        'You have used 80% of your $type budget. '
        'Total spent: RM ${after.toStringAsFixed(2)}.';
  }

  if (level == null) return;

  final alertKey =
      '${type}_${periodKey}_${level}_${limit.toStringAsFixed(2)}';

  if (_sentAlertKeys.contains(alertKey)) return;

  if (_userId == null) return;

  // Save the alert key first to prevent duplicate notifications.
  await _firestore.collection('users').doc(_userId).set(
    {
      'budgetAlertKeys': FieldValue.arrayUnion([alertKey]),
    },
    SetOptions(merge: true),
  );

  _sentAlertKeys.add(alertKey);

  final notificationId = DateTime.now()
      .millisecondsSinceEpoch
      .remainder(2147483647);

  await NotificationService.instance.showBudgetAlert(
    title: title,
    body: body,
    id: notificationId,
  );
}

  Future<void> _checkBudgetAlerts({
    required double previousDaily,
    required double previousMonthly,
  }) async {
    if (_budget == null) return;

    final now = DateTime.now();

    final dailyKey =
      '${now.year}-${now.month}-${now.day}';

    final monthlyKey =
      '${now.year}-${now.month}';

    await _checkSingleLimit(
      type: 'Daily',
      before: previousDaily,
      after: dailyExpenses,
      limit: _budget!.dailyLimit,
      periodKey: dailyKey,
    );

    await _checkSingleLimit(
      type: 'Monthly',
      before: previousMonthly,
      after: monthlyExpenses,
      limit: _budget!.amount,
      periodKey: monthlyKey,
    );
  }

}