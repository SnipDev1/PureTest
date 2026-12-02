#include <stdio.h>
#include <windows.h>
#include <locale.h>
#include <omp.h>

// Вычисление числа Пи с алгоритмической оптимизацией и OpenMP (O(N))
// Диапазон [0, n) делится на T непрерывных блоков; каждый поток один раз
// вычисляет начальные sign и denom своего блока, а затем выполняет
// оптимизированный цикл из ПЗ1 (denom += 2.0, sign = -sign).
DOUBLE calc_pi_omp( ULONGLONG n, UINT threads_number )
{
   if ( threads_number > 0 )
      omp_set_num_threads( (int)threads_number );

   DOUBLE a = omp_get_wtime( );
   DOUBLE s = 0.0;

#pragma omp parallel reduction( + : s )
   {
      UINT T = (UINT)omp_get_num_threads( );
      UINT id = (UINT)omp_get_thread_num( );

      ULONGLONG chunk = n / T;
      ULONGLONG rem = n % T;
      ULONGLONG lo = id * chunk + ( id < rem ? id : rem );
      ULONGLONG hi = lo + chunk + ( id < rem ? 1ULL : 0ULL );

      DOUBLE sign = ( lo % 2 == 0 ) ? 1.0 : -1.0;
      DOUBLE denom = 2.0 * (DOUBLE)lo + 1.0;

      for ( ULONGLONG i = lo; i < hi; i++ )
      {
         s += sign / denom;
         denom += 2.0;
         sign = -sign;
      }
   }

   DOUBLE pi = 4.0 * s;
   DOUBLE b = omp_get_wtime( );
   printf_s( "Затраченное время: %.6lf сек.\n", b - a );
   return pi;
}

int main( )
{
   setlocale( LC_CTYPE, "" );

   ULONGLONG n = 0;
   UINT threads = 0;

   printf_s( "Введите количество членов ряда: " );
   if ( scanf_s( "%llu", &n ) != 1 ) return 1;

   printf_s( "Введите количество потоков: " );
   if ( scanf_s( "%u", &threads ) != 1 ) threads = 0;

   DOUBLE pi = calc_pi_omp( n, threads );
   printf_s( "pi = %.30lf\n", pi );
   return 0;
}
