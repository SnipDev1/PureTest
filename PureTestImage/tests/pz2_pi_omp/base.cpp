#include <stdio.h>
#include <windows.h>
#include <locale.h>
#include <omp.h>

// Вычисление числа Пи (однопоточная версия с алгоритмической оптимизацией из ПЗ1, O(N))
DOUBLE calc_pi( ULONGLONG n )
{
   DOUBLE a = omp_get_wtime( );
   DOUBLE s = 0.0;
   DOUBLE sign = 1.0;
   DOUBLE denom = 1.0;

   for ( ULONGLONG i = 0; i < n; i++ )
   {
      s += sign / denom;
      denom += 2.0;
      sign = -sign;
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
   printf_s( "Введите количество членов ряда: " );
   if ( scanf_s( "%llu", &n ) != 1 ) return 1;
   DOUBLE pi = calc_pi( n );
   printf_s( "pi = %.30lf\n", pi );
   return 0;
}
