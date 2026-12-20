import 'package:field_service/app/router/app_routes.dart';
import 'package:field_service/features/admin/presentation/pages/admin_home_page.dart';
import 'package:field_service/features/authentication/domain/entities/app_user.dart';
import 'package:field_service/features/authentication/presentation/pages/login_page.dart';
import 'package:field_service/features/jobs/domain/entities/job.dart';
import 'package:field_service/features/jobs/domain/entities/job_customer_info.dart';
import 'package:field_service/features/jobs/domain/entities/job_status.dart';
import 'package:field_service/features/jobs/presentation/pages/job_details_page.dart';
import 'package:field_service/features/jobs/presentation/pages/jobs_page.dart';
import 'package:field_service/features/technician/presentation/pages/technician_home_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/app_test_harness.dart';

const tech = AppUser(id: 'demo-tech', email: 'jonas@example.com', role: 'technician',
  name: 'Jonas Weber', employeeId: 'emp-tech', employeeCode: 'T-001');
const admin = AppUser(id: 'demo-admin', email: 'anna@example.com', role: 'admin',
  name: 'Anna Keller', employeeId: 'emp-admin', employeeCode: 'A-001');
const customer = JobCustomerInfo(name: 'Familie Hoffmann', phone: '030 000000',
  address: 'Musterstraße 12', city: 'Berlin', postalCode: '10115');

Job demoJob(int n, String name, String status, String type, String description) {
  final date = DateTime.now().subtract(Duration(days: n == 1048 ? 1 : 3));
  return Job(id: 'demo-$n', jobNumber: n, customerId: 'demo-customer-$n',
    customerName: name, assignedEmployeeId: 'emp-tech', assignedEmployeeName: 'Jonas Weber',
    jobType: type, description: description, status: JobStatus(status),
    assignedAt: date, createdAt: date, updatedAt: date,
    startedAt: status == JobStatus.inProgress ? date : null,
    completedAt: status == JobStatus.completed ? date : null,
    expiresAt: date.add(const Duration(days: 365)));
}

List<Job> get jobs => [
  demoJob(1048, 'Familie Hoffmann', JobStatus.inProgress, 'kitchen_renovation', 'Arbeitsplatte tauschen und Spüle neu anschließen.'),
  demoJob(1051, 'Lena Brandt', JobStatus.assigned, 'home_renovation', 'Wände vorbereiten und streichen.'),
  demoJob(1052, 'Max Müller', JobStatus.assigned, 'kitchen_renovation', 'Küchenschränke montieren.'),
  demoJob(1045, 'Familie Fischer', JobStatus.completed, 'home_renovation', 'Türrahmen erneuern.'),
  demoJob(1042, 'Paul Wagner', JobStatus.completed, 'kitchen_renovation', 'Armatur austauschen.'),
];

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  Future<void> capture(WidgetTester tester, String name, Finder page) async {
    await tester.pumpAndSettle();
    expect(page, findsOneWidget);
    expect(tester.takeException(), isNull);
    await binding.takeScreenshot(name);
  }

  testWidgets('German login on iPad', (tester) async {
    final app = AppTestHarness();
    await app.configure(localeCode: 'de', withCustomers: true);
    await app.pump(tester);
    await capture(tester, '01_sign_in', find.byType(LoginPage));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await app.dispose();
  });

  testWidgets('Technician dashboard, jobs and details on iPad', (tester) async {
    final app = AppTestHarness();
    await app.configure(user: tech, localeCode: 'de', withCustomers: true,
      jobs: jobs, jobCustomers: {'demo-1048': customer},
      alreadyStartedJobIds: {'demo-1048'});
    await app.pump(tester);
    await capture(tester, '02_technician_dashboard', find.byType(TechnicianHomePage));
    app.router.go(AppRoutes.jobs);
    await capture(tester, '03_jobs_list', find.byType(JobsPage));
    app.router.go('/jobs/demo-1048');
    await capture(tester, '04_job_details', find.byType(JobDetailsPage));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await app.dispose();
  });

  testWidgets('Administrator dashboard on iPad', (tester) async {
    final app = AppTestHarness();
    await app.configure(user: admin, localeCode: 'de', withCustomers: true, jobs: jobs);
    await app.pump(tester);
    await capture(tester, '05_admin_dashboard', find.byType(AdminHomePage));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await app.dispose();
  });
}
