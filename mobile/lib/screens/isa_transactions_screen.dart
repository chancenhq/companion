import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import '../l10n/app_localizations.dart';
import '../models/isa_transaction.dart';
import '../providers/auth_provider.dart';
import '../providers/isa_transactions_provider.dart';
import '../theme/sure_colors.dart';
import '../theme/sure_spacing.dart';
import '../theme/sure_tokens.dart';
import '../widgets/data_error_cards.dart';
import '../widgets/money_text.dart';
import '../widgets/sure_button.dart';
import '../widgets/sure_card.dart';
import '../widgets/sure_icon.dart';
import '../widgets/sure_list_group.dart';
import '../widgets/verify_email_card.dart';

class IsaTransactionsScreen extends StatefulWidget {
  const IsaTransactionsScreen({super.key});

  @override
  State<IsaTransactionsScreen> createState() => _IsaTransactionsScreenState();
}

class _IsaTransactionsScreenState extends State<IsaTransactionsScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    if (!mounted) return;
    final token = await context.read<AuthProvider>().getValidAccessToken();
    if (!mounted || token == null) return;
    await context.read<IsaTransactionsProvider>().load(token);
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      onRefresh: _load,
      child: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final provider = context.watch<IsaTransactionsProvider>();
    final txns = provider.transactions;

    // First load (or a retry with nothing cached): full-screen spinner. On a
    // refresh with data already on screen, keep the list and let the
    // RefreshIndicator show its own spinner instead of blanking the screen.
    if (provider.isLoading && txns == null) {
      return const Center(child: CircularProgressIndicator());
    }

    if (provider.verificationRequired) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [VerifyEmailCard(onVerified: _load)],
      );
    }

    final hasData = txns != null && txns.isNotEmpty;
    if (hasData) {
      return _buildList(txns, provider);
    }

    if (provider.networkError) {
      return _scrollWrap(DataErrorCard(
        icon: Icons.wifi_off_rounded,
        iconColor: const Color(0xFFE53935),
        title: 'No internet connection',
        body: 'Your payment history will load once you\'re back online. '
            'Pull down or tap Retry to try again.',
        onRetry: _load,
      ));
    }
    if (provider.upstreamError) {
      return _scrollWrap(DataErrorCard(
        icon: Icons.error_outline_rounded,
        iconColor: const Color(0xFFE53935),
        title: 'Unable to load payments',
        body: 'The data service returned an unexpected error. '
            'This is usually temporary — pull down or tap Retry to try again.',
        onRetry: _load,
      ));
    }
    if (provider.unavailable) {
      return _scrollWrap(const DataErrorCard(
        icon: Icons.cloud_off_rounded,
        iconColor: Color(0xFF986EF9),
        title: 'Payment data temporarily unavailable',
        body:
            'We\'re having trouble reaching the Chancen data service right now. '
            'Your payments will appear once the connection is restored. '
            'Pull down to refresh and try again.',
      ));
    }

    return _buildEmpty(context, message: 'No transactions found.');
  }

  Widget _buildList(
      List<IsaTransaction> txns, IsaTransactionsProvider provider) {
    final showStale =
        provider.networkError || provider.upstreamError || provider.unavailable;

    return PaymentsList(
      transactions: txns,
      staleBanner: showStale
          ? StaleDataBanner(
              lastSyncedAt: provider.lastSyncedAt,
              onRetry: _load,
              isNetworkError: provider.networkError,
            )
          : null,
    );
  }

  /// Wraps an error card in a scrollable list so pull-to-refresh still works
  /// when there's nothing else on screen.
  Widget _scrollWrap(Widget child) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 16),
      children: [child],
    );
  }

  Widget _buildEmpty(BuildContext context, {required String message}) {
    return ListView(
      children: [
        SizedBox(height: MediaQuery.of(context).size.height * 0.3),
        Center(
          child: Column(
            children: [
              Icon(Icons.receipt_long_outlined,
                  size: 48,
                  color: Theme.of(context).colorScheme.outlineVariant),
              const SizedBox(height: 12),
              Text(message,
                  style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant),
                  textAlign: TextAlign.center),
            ],
          ),
        ),
      ],
    );
  }
}

/// The grouped-by-category payments list. Kept as a standalone widget so it can
/// be rendered (and tested) from a plain list of transactions, independent of
/// the provider-based loading in [IsaTransactionsScreen].
class PaymentsList extends StatelessWidget {
  const PaymentsList({
    super.key,
    required this.transactions,
    this.staleBanner,
  });

  final List<IsaTransaction> transactions;

  /// Optional banner shown above the list when cached payments are still on
  /// screen after a failed refresh.
  final Widget? staleBanner;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);

    final grouped = <IsaPaymentCategory, List<IsaTransaction>>{
      for (final category in IsaPaymentCategory.values) category: [],
    };
    for (final transaction in transactions) {
      grouped[transaction.category]!.add(transaction);
    }

    // The summary totals and per-section subtotals share one representative
    // currency: the first payment that declares one. Mixed-currency accounts
    // aren't expected, so this keeps the header readable without per-row symbols.
    final currency = transactions
        .map((t) => t.currency.trim())
        .firstWhere((c) => c.isNotEmpty, orElse: () => '');

    double totalFor(IsaPaymentCategory category) =>
        grouped[category]!.fold<double>(0, (sum, t) => sum + t.amount);

    return ListView(
      padding: const EdgeInsets.fromLTRB(
        SureSpacing.xl,
        SureSpacing.xl,
        SureSpacing.xl,
        SureSpacing.huge,
      ),
      children: [
        if (staleBanner != null) ...[
          staleBanner!,
          const SizedBox(height: SureSpacing.xl),
        ],
        Row(
          children: [
            Expanded(
              child: Text(
                'Payments',
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
              ),
            ),
            IconButton(
              tooltip: l.paymentsExplainerAction,
              onPressed: () => _showPaymentsExplainer(context),
              icon: SureIcon(
                SureIcons.circleInfo,
                size: SureIconSize.lg,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
          ],
        ),
        const SizedBox(height: SureSpacing.lg),
        _PaymentsSummary(
          financed: _formatMoney(
              totalFor(IsaPaymentCategory.chancenFunding), currency),
          repaid: _formatMoney(
              totalFor(IsaPaymentCategory.balanceReduction), currency),
          fees: _formatMoney(
              totalFor(IsaPaymentCategory.noPrincipalEffect), currency),
        ),
        const SizedBox(height: SureSpacing.xxxl),
        for (final category in IsaPaymentCategory.values)
          ..._section(
            context,
            category: category,
            transactions: grouped[category]!,
            subtotal: _formatMoney(totalFor(category), currency),
          ),
      ],
    );
  }
}

/// The three-stat header: financed by Chancen, repaid by the member, and fees
/// that leave the balance unchanged.
class _PaymentsSummary extends StatelessWidget {
  const _PaymentsSummary({
    required this.financed,
    required this.repaid,
    required this.fees,
  });

  final String financed;
  final String repaid;
  final String fees;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    const gap = SureSpacing.md;
    final baseValueStyle = SureMoney.tabular(
      Theme.of(context).textTheme.titleMedium?.copyWith(
            fontWeight: SureTokens.weightSemibold,
          ),
    );
    final scaler = MediaQuery.textScalerOf(context);
    final textDirection = Directionality.of(context);

    return SureCard(
      elevated: false,
      child: LayoutBuilder(
        builder: (context, constraints) {
          // All three amounts share one size: find the widest value at the base
          // style and scale every value down by the same factor so the longest
          // fits its column. Strict uniformity, no per-column divergence.
          final columnWidth = (constraints.maxWidth - gap * 2) / 3;
          final widest = [financed, repaid, fees]
              .map((v) =>
                  _measureWidth(v, baseValueStyle, scaler, textDirection))
              .reduce(math.max);
          final scale =
              (widest > columnWidth && widest > 0) ? columnWidth / widest : 1.0;
          final valueStyle = baseValueStyle.copyWith(
            fontSize: (baseValueStyle.fontSize ?? 16) * scale,
          );

          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _SummaryStat(
                    label: l.paymentsSummaryFinanced,
                    value: financed,
                    valueStyle: valueStyle),
              ),
              const SizedBox(width: gap),
              Expanded(
                child: _SummaryStat(
                    label: l.paymentsSummaryRepaid,
                    value: repaid,
                    valueStyle: valueStyle),
              ),
              const SizedBox(width: gap),
              Expanded(
                child: _SummaryStat(
                    label: l.paymentsSummaryFees,
                    value: fees,
                    valueStyle: valueStyle),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Width [text] occupies on one line at [style], including the user's text
/// scale — used to compute a shared scale across the summary stats.
double _measureWidth(
  String text,
  TextStyle style,
  TextScaler scaler,
  ui.TextDirection textDirection,
) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: textDirection,
    maxLines: 1,
    textScaler: scaler,
  )..layout();
  return painter.width;
}

class _SummaryStat extends StatelessWidget {
  const _SummaryStat({
    required this.label,
    required this.value,
    required this.valueStyle,
  });

  final String label;
  final String value;
  final TextStyle valueStyle;

  @override
  Widget build(BuildContext context) {
    final palette = SureColors.of(context).palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: palette.textSecondary,
              ),
        ),
        const SizedBox(height: SureSpacing.xs),
        Text(value, maxLines: 1, softWrap: false, style: valueStyle),
      ],
    );
  }
}

List<Widget> _section(
  BuildContext context, {
  required IsaPaymentCategory category,
  required List<IsaTransaction> transactions,
  required String subtotal,
}) {
  if (transactions.isEmpty) return const [];

  return [
    _PaymentSectionHeader(
      title: _sectionTitle(context, category),
      amount: subtotal,
    ),
    const SizedBox(height: SureSpacing.md),
    SureListGroup(
      children: [
        for (final transaction in transactions)
          _PaymentRow(transaction: transaction),
      ],
    ),
    const SizedBox(height: SureSpacing.xxxl),
  ];
}

/// Section header with the group label on the left and its subtotal on the
/// right. Sentence-cased to match the design (not the uppercase micro-label
/// [SureListGroup] renders for its own `header`).
class _PaymentSectionHeader extends StatelessWidget {
  const _PaymentSectionHeader({required this.title, required this.amount});

  final String title;
  final String amount;

  @override
  Widget build(BuildContext context) {
    final palette = SureColors.of(context).palette;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: SureSpacing.xs),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    color: palette.textSecondary,
                    fontWeight: SureTokens.weightSemibold,
                  ),
            ),
          ),
          const SizedBox(width: SureSpacing.md),
          Text(
            amount,
            style: SureMoney.tabular(
              Theme.of(context).textTheme.titleSmall?.copyWith(
                    fontWeight: SureTokens.weightSemibold,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> _showPaymentsExplainer(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) {
      final l = AppLocalizations.of(context);
      final palette = SureColors.of(context).palette;

      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          SureSpacing.xl,
          0,
          SureSpacing.xl,
          SureSpacing.xl,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SureIcon(
              SureIcons.circleInfo,
              size: SureIconSize.xl,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(height: SureSpacing.lg),
            Text(
              l.paymentsExplainerTitle,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    fontWeight: SureTokens.weightSemibold,
                  ),
            ),
            const SizedBox(height: SureSpacing.sm),
            Text(
              l.paymentsExplainerBody,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: palette.textSecondary,
                  ),
            ),
            const SizedBox(height: SureSpacing.xxl),
            SureButton(
              label: l.commonClose,
              onPressed: () => Navigator.pop(context),
              variant: SureButtonVariant.secondary,
              size: SureButtonSize.lg,
              fullWidth: true,
            ),
          ],
        ),
      );
    },
  );
}

class _PaymentRow extends StatelessWidget {
  const _PaymentRow({required this.transaction});

  final IsaTransaction transaction;

  @override
  Widget build(BuildContext context) {
    final palette = SureColors.of(context).palette;

    return SureListRow(
      leading: _PaymentTypeIcon(category: transaction.category),
      title: _paymentTitle(context, transaction),
      onTap: () => _showPaymentDetails(context, transaction),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _formatAmount(transaction),
            style: SureMoney.tabular(
              Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontWeight: SureTokens.weightSemibold,
                  ),
            ),
          ),
          const SizedBox(width: SureSpacing.md),
          SureIcon(
            SureIcons.chevronRight,
            size: SureIconSize.md,
            color: palette.textSubdued,
          ),
        ],
      ),
    );
  }
}

class _PaymentTypeIcon extends StatelessWidget {
  const _PaymentTypeIcon({required this.category});

  final IsaPaymentCategory category;

  @override
  Widget build(BuildContext context) {
    final palette = SureColors.of(context).palette;
    // The design accents the whole payments screen in Chancen green rather than
    // the DS blue "info" token; funding paid by Chancen leads with the brand green.
    final brandGreen = Theme.of(context).colorScheme.primary;
    final (icon, foreground, background) = switch (category) {
      IsaPaymentCategory.chancenFunding => (
          SureIcons.handCoins,
          brandGreen,
          brandGreen.withValues(alpha: 0.1),
        ),
      IsaPaymentCategory.balanceReduction => (
          SureIcons.trendingDown,
          palette.success,
          palette.success.withValues(alpha: 0.1),
        ),
      IsaPaymentCategory.noPrincipalEffect => (
          SureIcons.receipt,
          palette.textSecondary,
          palette.surfaceInset,
        ),
      IsaPaymentCategory.other => (
          SureIcons.receipt,
          palette.textSecondary,
          palette.surfaceInset,
        ),
    };

    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(SureTokens.radiusLg),
      ),
      child: SureIcon(icon, size: SureIconSize.md, color: foreground),
    );
  }
}

Future<void> _showPaymentDetails(
  BuildContext context,
  IsaTransaction transaction,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) {
      final l = AppLocalizations.of(context);
      final palette = SureColors.of(context).palette;
      final recordedType = transaction.paymentType.trim();
      final isUnclassified = transaction.category == IsaPaymentCategory.other;

      return SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          SureSpacing.xl,
          0,
          SureSpacing.xl,
          SureSpacing.xl + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l.paymentsDetailTitle,
              style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                    fontWeight: SureTokens.weightSemibold,
                  ),
            ),
            const SizedBox(height: SureSpacing.xxl),
            Center(
              child: Column(
                children: [
                  _PaymentTypeIcon(category: transaction.category),
                  const SizedBox(height: SureSpacing.lg),
                  Text(
                    _formatAmount(transaction),
                    style: SureMoney.tabular(
                      Theme.of(context).textTheme.headlineMedium?.copyWith(
                            fontWeight: SureTokens.weightSemibold,
                          ),
                    ),
                  ),
                  const SizedBox(height: SureSpacing.xs),
                  Text(
                    _effectLabel(context, transaction.category),
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: palette.textSecondary,
                        ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: SureSpacing.xxxl),
            SureCard(
              elevated: false,
              child: Text(
                _categoryDescription(context, transaction.category),
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: palette.textSecondary,
                    ),
              ),
            ),
            const SizedBox(height: SureSpacing.xxxl),
            SureListGroup(
              children: [
                SureListRow(
                  title: l.paymentsDetailRecordedType,
                  subtitle: isUnclassified
                      ? (recordedType.isEmpty
                          ? l.paymentsUnknownValue
                          : recordedType)
                      : null,
                  trailing: isUnclassified
                      ? null
                      : Text(_paymentTitle(context, transaction)),
                ),
                SureListRow(
                  title: l.paymentsDetailDate,
                  trailing: Text(_formatDate(transaction.paymentDate)),
                ),
                SureListRow(
                  title: l.paymentsDetailCurrency,
                  trailing: Text(
                    transaction.currency.trim().isEmpty
                        ? l.paymentsUnknownValue
                        : transaction.currency,
                  ),
                ),
              ],
            ),
            const SizedBox(height: SureSpacing.xxxl),
            SureButton(
              label: l.commonClose,
              onPressed: () => Navigator.pop(context),
              variant: SureButtonVariant.secondary,
              size: SureButtonSize.lg,
              fullWidth: true,
            ),
          ],
        ),
      );
    },
  );
}

String _formatAmount(IsaTransaction transaction) {
  return _formatMoney(transaction.amount, transaction.currency);
}

String _formatMoney(double amount, String currency) {
  final symbol = currency.trim();
  return NumberFormat.currency(
    symbol: symbol.isEmpty ? '' : '$symbol ',
    decimalDigits: amount % 1 == 0 ? 0 : 2,
  ).format(amount);
}

String _formatDate(String raw) {
  if (raw.isEmpty) return '—';
  try {
    final date = DateTime.parse(raw);
    return DateFormat('dd MMM yyyy').format(date);
  } catch (_) {
    return raw;
  }
}

String _sectionTitle(BuildContext context, IsaPaymentCategory category) {
  final l = AppLocalizations.of(context);
  return switch (category) {
    IsaPaymentCategory.chancenFunding => l.paymentsChancenFundingSection,
    IsaPaymentCategory.balanceReduction => l.paymentsBalanceReductionSection,
    IsaPaymentCategory.noPrincipalEffect => l.paymentsNoPrincipalEffectSection,
    IsaPaymentCategory.other => l.paymentsOtherSection,
  };
}

/// How the payment moves the member's ISA balance — shown under the amount in
/// the detail sheet. Distinct from [_sectionTitle]: Chancen funding is grouped
/// as "Paid by Chancen" in the list but described as increasing the balance here.
String _effectLabel(BuildContext context, IsaPaymentCategory category) {
  final l = AppLocalizations.of(context);
  return switch (category) {
    IsaPaymentCategory.chancenFunding => l.paymentsEffectIncreases,
    IsaPaymentCategory.balanceReduction => l.paymentsEffectReduces,
    IsaPaymentCategory.noPrincipalEffect => l.paymentsEffectNoChange,
    IsaPaymentCategory.other => l.paymentsEffectOther,
  };
}

String _paymentTitle(BuildContext context, IsaTransaction transaction) {
  final l = AppLocalizations.of(context);
  return switch (transaction.normalizedPaymentType) {
    'admin fee' => l.paymentsItemAdministrationFee,
    'application fee' || 'application fees' => l.paymentsItemApplicationFee,
    'deposit' => l.paymentsItemDeposit,
    'dropout penalty' || 'drop out penalty' => l.paymentsItemDropoutPenalty,
    'penalty fee' => l.paymentsItemPenaltyFee,
    'pei payment' => l.paymentsItemChancenFunding,
    'cobooth monthly flat payment' => l.paymentsItemMonthlyPayment,
    'cobooth payment' => l.paymentsItemBalancePayment,
    'commitment fee' || 'commitment fees' => l.paymentsItemCommitmentPayment,
    'commitment payment' => l.paymentsItemCommitmentPayment,
    'contribution fee' => l.paymentsItemContributionPayment,
    'drop out fee' => l.paymentsItemDropoutPayment,
    'repayment' || 'repayment fee' => l.paymentsItemRepayment,
    'write off collection payment' => l.paymentsItemCollectionPayment,
    _ => l.paymentsOtherItem,
  };
}

String _categoryDescription(
  BuildContext context,
  IsaPaymentCategory category,
) {
  final l = AppLocalizations.of(context);
  return switch (category) {
    IsaPaymentCategory.chancenFunding => l.paymentsChancenFundingDescription,
    IsaPaymentCategory.balanceReduction =>
      l.paymentsBalanceReductionDescription,
    IsaPaymentCategory.noPrincipalEffect =>
      l.paymentsNoPrincipalEffectDescription,
    IsaPaymentCategory.other => l.paymentsOtherDescription,
  };
}
