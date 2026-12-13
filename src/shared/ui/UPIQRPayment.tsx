import { useState } from 'react';
import QRCode from 'react-qr-code';
import { CheckCircle2, Copy, Smartphone, X, RefreshCw, AlertCircle } from 'lucide-react';

interface UPIQRPaymentProps {
  amount?: number;
  partyName?: string;
  initialRefNumber?: string;
  onClose: () => void;
  onMarkDone: (referenceNumber: string) => void;
}

// ── UPI CONFIGURATION (FROM ENVIRONMENT) ───────────────────────────────────
const UPI_ID = (import.meta.env.VITE_UPI_ID || '').trim();
const BUSINESS_NAME = (import.meta.env.VITE_BUSINESS_NAME || 'DistroTrack').trim();

export function UPIQRPayment({
  amount,
  partyName,
  initialRefNumber = '',
  onClose,
  onMarkDone,
}: UPIQRPaymentProps) {
  const [step, setStep] = useState<'qr' | 'confirm'>(UPI_ID ? 'qr' : 'confirm');
  const [refNumber, setRefNumber] = useState(initialRefNumber);
  const [refError, setRefError] = useState('');
  const [copied, setCopied] = useState(false);

  const upiString = amount
    ? `upi://pay?pa=${UPI_ID}&pn=${encodeURIComponent(BUSINESS_NAME)}&am=${amount.toFixed(2)}&cu=INR&tn=${encodeURIComponent(partyName ? `Payment from ${partyName}` : 'DistroTrack Payment')}`
    : `upi://pay?pa=${UPI_ID}&pn=${encodeURIComponent(BUSINESS_NAME)}&cu=INR`;

  function copyUPI() {
    if (!UPI_ID) return;
    navigator.clipboard.writeText(UPI_ID).then(() => {
      setCopied(true);
      setTimeout(() => setCopied(false), 2000);
    });
  }

  function handleMarkDone() {
    const trimmed = refNumber.trim();
    if (!trimmed) {
      setRefError('UPI Reference / UTR number is required before recording payment.');
      return;
    }
    setRefError('');
    onMarkDone(trimmed);
  }

  return (
    <div className="fixed inset-0 z-[100] bg-black/70 backdrop-blur-sm flex items-end sm:items-center justify-center p-0 sm:p-4">
      <div className="bg-white dark:bg-surface-900 rounded-t-3xl sm:rounded-3xl max-w-sm w-full overflow-hidden shadow-2xl border border-surface-200 dark:border-surface-700">
        {/* ── HEADER ── */}
        <div
          className="relative px-5 pt-5 pb-6 text-white overflow-hidden"
          style={{
            background: 'linear-gradient(135deg, #FF6B00 0%, #FF8C00 40%, #FFA500 70%, #FFBE00 100%)',
          }}
        >
          <div className="absolute -top-6 -right-6 h-24 w-24 rounded-full bg-white/10" />
          <div className="absolute top-2 right-8 h-12 w-12 rounded-full bg-white/10" />

          <button
            type="button"
            onClick={onClose}
            className="absolute top-4 right-4 p-1 rounded-full bg-white/20 hover:bg-white/30 transition-colors cursor-pointer"
          >
            <X className="h-4 w-4 text-white" />
          </button>

          <div className="flex items-center gap-2 mb-1">
            <div className="h-6 w-6 bg-white rounded flex items-center justify-center">
              <Smartphone className="h-3.5 w-3.5 text-orange-500" />
            </div>
            <span className="text-[11px] font-bold tracking-wider uppercase text-orange-100">
              Online Payment — UPI
            </span>
          </div>

          <div className="text-white font-black text-2xl tracking-tight">{BUSINESS_NAME}</div>
          <div className="text-orange-100 text-xs mt-0.5 font-medium">
            {UPI_ID ? (
              <>
                VPA ID: <span className="font-mono font-bold text-white">{UPI_ID}</span>
              </>
            ) : (
              <span>QR Not Configured — Manual UTR Entry Enabled</span>
            )}
          </div>

          {partyName && (
            <div className="mt-2 bg-white/20 rounded-xl px-3 py-1.5 inline-block">
              <span className="text-[11px] font-bold text-white">Collecting from: {partyName}</span>
            </div>
          )}
        </div>

        {UPI_ID && step === 'qr' ? (
          <div className="p-5 space-y-4">
            {amount && amount > 0 && (
              <div className="text-center bg-emerald-50 dark:bg-emerald-950/30 border border-emerald-200 dark:border-emerald-800/40 rounded-2xl py-2">
                <div className="text-2xl font-black text-emerald-700 dark:text-emerald-300">
                  ₹{amount.toLocaleString('en-IN', { minimumFractionDigits: 2 })}
                </div>
                <div className="text-[11px] text-emerald-600 dark:text-emerald-400 font-semibold uppercase tracking-wider">
                  Amount to Collect
                </div>
              </div>
            )}

            <div className="flex flex-col items-center gap-3">
              <div className="bg-white p-4 rounded-2xl shadow-md border-4 border-orange-100">
                <QRCode value={upiString} size={180} bgColor="#ffffff" fgColor="#1a1a1a" level="M" />
              </div>
              <p className="text-xs text-surface-500 dark:text-surface-400 text-center font-medium">
                Ask the customer to scan with any UPI app
              </p>
            </div>

            <div className="bg-surface-50 dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl p-3">
              <div className="text-[10px] text-center text-surface-500 dark:text-surface-400 font-bold uppercase tracking-wider mb-2">
                Accepted with all UPI Apps
              </div>
              <div className="flex items-center justify-center gap-3 text-[11px] font-bold text-surface-600 dark:text-surface-300 flex-wrap">
                {['GPay', 'PhonePe', 'Paytm', 'BHIM', 'ICICI iMobile', 'Pockets'].map((app) => (
                  <span key={app} className="bg-white dark:bg-surface-700 rounded-lg px-2 py-0.5 shadow-sm border border-surface-200 dark:border-surface-600">
                    {app}
                  </span>
                ))}
              </div>
            </div>

            <button
              type="button"
              onClick={copyUPI}
              className="w-full flex items-center justify-center gap-2 py-2.5 rounded-xl border border-surface-300 dark:border-surface-600 bg-surface-50 dark:bg-surface-800 text-xs font-bold text-surface-700 dark:text-surface-300 hover:bg-surface-100 dark:hover:bg-surface-700 transition-colors cursor-pointer"
            >
              {copied ? (
                <>
                  <CheckCircle2 className="h-4 w-4 text-emerald-500" /> UPI ID Copied!
                </>
              ) : (
                <>
                  <Copy className="h-4 w-4" /> Copy UPI ID: {UPI_ID}
                </>
              )}
            </button>

            <button
              type="button"
              onClick={() => setStep('confirm')}
              className="w-full py-3 rounded-xl bg-gradient-to-r from-orange-500 to-amber-500 hover:from-orange-600 hover:to-amber-600 text-white text-sm font-black shadow-md transition-all cursor-pointer flex items-center justify-center gap-2"
            >
              <CheckCircle2 className="h-4.5 w-4.5" />
              Enter UTR & Confirm Payment
            </button>
          </div>
        ) : (
          <div className="p-5 space-y-4">
            {!UPI_ID && (
              <div className="p-3 rounded-xl bg-amber-50 dark:bg-amber-950/30 border border-amber-200 dark:border-amber-800/50 flex items-start gap-2">
                <AlertCircle className="h-4 w-4 text-amber-600 dark:text-amber-400 shrink-0 mt-0.5" />
                <p className="text-[11px] text-amber-800 dark:text-amber-300 leading-relaxed">
                  UPI QR display is not configured (<code className="font-mono">VITE_UPI_ID</code> unset). Enter the customer&apos;s UTR / transaction reference below to record this online payment.
                </p>
              </div>
            )}

            <div className="text-center">
              <div className="h-12 w-12 rounded-full bg-orange-100 dark:bg-orange-950/40 flex items-center justify-center mx-auto mb-2 border-2 border-orange-200 dark:border-orange-800/50">
                <Smartphone className="h-6 w-6 text-orange-600 dark:text-orange-400" />
              </div>
              <h3 className="font-black text-surface-900 dark:text-white text-base">
                Confirm Online / UPI UTR
              </h3>
              <p className="text-xs text-surface-500 dark:text-surface-400 mt-1">
                Payment will stay <span className="font-semibold text-amber-600 dark:text-amber-400">Pending Verification</span> until Admin confirms bank settlement.
              </p>
            </div>

            {amount && amount > 0 && (
              <div className="bg-emerald-50 dark:bg-emerald-950/30 border border-emerald-200 dark:border-emerald-800/40 rounded-xl px-4 py-2.5 text-center">
                <div className="text-xl font-black text-emerald-700 dark:text-emerald-300">
                  ₹{amount.toLocaleString('en-IN', { minimumFractionDigits: 2 })}
                </div>
                {partyName && (
                  <div className="text-[11px] text-emerald-600 dark:text-emerald-400 font-medium mt-0.5">
                    from {partyName}
                  </div>
                )}
              </div>
            )}

            <div className="space-y-1">
              <label className="text-xs font-bold text-surface-700 dark:text-surface-300 block">
                UPI Reference / UTR Number *
              </label>
              <input
                type="text"
                value={refNumber}
                onChange={(e) => {
                  setRefNumber(e.target.value);
                  if (refError && e.target.value.trim()) setRefError('');
                }}
                placeholder="e.g. 423512345678"
                className={`w-full h-10 px-3 text-xs font-mono border rounded-xl bg-white dark:bg-surface-800 text-surface-900 dark:text-surface-100 focus:outline-none focus:ring-2 ${
                  refError
                    ? 'border-rose-500 focus:ring-rose-400/40'
                    : 'border-surface-300 dark:border-surface-600 focus:ring-orange-400/40'
                }`}
              />
              {refError ? (
                <p className="text-[11px] font-semibold text-rose-600 dark:text-rose-400">{refError}</p>
              ) : (
                <p className="text-[10px] text-surface-400">
                  Required: enter the exact UTR / transaction reference from the UPI payment app
                </p>
              )}
            </div>

            <div className="flex gap-2">
              {UPI_ID ? (
                <button
                  type="button"
                  onClick={() => setStep('qr')}
                  className="flex-1 py-2.5 rounded-xl border border-surface-300 dark:border-surface-600 text-xs font-bold text-surface-700 dark:text-surface-300 cursor-pointer flex items-center justify-center gap-1.5 hover:bg-surface-50 dark:hover:bg-surface-800"
                >
                  <RefreshCw className="h-3.5 w-3.5" /> Show QR
                </button>
              ) : (
                <button
                  type="button"
                  onClick={onClose}
                  className="flex-1 py-2.5 rounded-xl border border-surface-300 dark:border-surface-600 text-xs font-bold text-surface-700 dark:text-surface-300 cursor-pointer hover:bg-surface-50 dark:hover:bg-surface-800"
                >
                  Cancel
                </button>
              )}
              <button
                type="button"
                onClick={handleMarkDone}
                className="flex-1 py-2.5 rounded-xl bg-emerald-600 hover:bg-emerald-700 text-white text-xs font-black shadow-md cursor-pointer flex items-center justify-center gap-1.5 transition-colors"
              >
                <CheckCircle2 className="h-4 w-4" /> Save UTR
              </button>
            </div>
          </div>
        )}
      </div>
    </div>
  );
}
